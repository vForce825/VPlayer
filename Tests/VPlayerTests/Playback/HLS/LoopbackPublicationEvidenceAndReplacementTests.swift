// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import CryptoKit
import CoreMedia
import Darwin
import Foundation
import Network
import XCTest
@testable import VPlayerPlayback

final class LoopbackPublicationEvidenceAndReplacementTests: LoopbackHTTPServerTestCase {
    func testPublicationCommitAtomicallyRefreshesRoutesHEADMetadataNewEpochAndOldHorizon() async throws {
        let clock = LockedClock(0)
        let fixture = try await Task20HTTPFixture.start(now: { clock.value })
        defer { fixture.shutdown() }
        let initial = try XCTUnwrap(fixture.task19.publisher.visible)
        let playlistPath = try XCTUnwrap(initial.participantVector.first { $0.participantID == 1 })
            .declaration.playlistURI(participantID: 1)
        let initialHEAD = try rawRequest(port: fixture.server.port, method: "HEAD", target: playlistPath)

        try await fixture.task19.offerBoth(count: 1)
        XCTAssertEqual(try fixture.task19.publisher.publish(ticket: fixture.task19.publisher.ticket,
            now: Task19.second), .published)
        let refreshed = try XCTUnwrap(fixture.task19.publisher.visible)
        let refreshedPlaylist = try XCTUnwrap(refreshed.media[1])
        let currentHEAD = try rawRequest(port: fixture.server.port, method: "HEAD", target: playlistPath)
        XCTAssertEqual(currentHEAD.status, 200)
        XCTAssertEqual(currentHEAD.headers["content-length"], String(refreshedPlaylist.raw.count))
        XCTAssertEqual(currentHEAD.headers["etag"], Self.etag(refreshedPlaylist.raw))
        XCTAssertNotEqual(currentHEAD.headers["etag"], initialHEAD.headers["etag"])
        let newlyAdvertised = try XCTUnwrap(refreshedPlaylist.resources.last)
        let newPath = try fixture.task19.store.resourceURI(newlyAdvertised,
            declaration: try XCTUnwrap(refreshed.participantVector.first { $0.participantID == 1 }).declaration)
        XCTAssertEqual(try rawRequest(port: fixture.server.port, target: newPath).status, 200)

        let oldKey = try XCTUnwrap(initial.media[1]?.resources.first)
        let oldPath = try fixture.task19.store.resourceURI(oldKey,
            declaration: try XCTUnwrap(initial.participantVector.first { $0.participantID == 1 }).declaration)
        try await fixture.task19.beginEpoch(2)
        try await fixture.task19.offerBoth(count: 1)
        XCTAssertEqual(try fixture.task19.publisher.publish(ticket: fixture.task19.publisher.ticket,
            now: Task19.second * 2), .published)
        let epochTwo = try XCTUnwrap(fixture.task19.publisher.visible)
        let epochTwoPlaylist = try XCTUnwrap(epochTwo.media[1])
        for key in [try XCTUnwrap(epochTwoPlaylist.initializationResources.last),
                    try XCTUnwrap(epochTwoPlaylist.resources.last)] {
            let path = try fixture.task19.store.resourceURI(key,
                declaration: try XCTUnwrap(epochTwo.participantVector.first { $0.participantID == 1 }).declaration)
            XCTAssertEqual(try rawRequest(port: fixture.server.port, target: path).status, 200)
        }
        XCTAssertEqual(try rawRequest(port: fixture.server.port, target: oldPath).status, 200)
        clock.value = Task19.second * 60
        fixture.task19.store.sweep(now: clock.value)
        XCTAssertEqual(try rawRequest(port: fixture.server.port, target: oldPath).status, 410)
    }

    func testFinalAACParticipantsRequireExactTerminalAndTimelineSetsBeforeServerVisibility()
        async throws {
        enum Mutation: CaseIterable {
            case missing
            case extra
            case crossedLifecycle
        }

        let crossedSeed = try await Task21RealAACSeed.make(
            itemGeneration: 20,
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(
                outputNonce: 51_099))
        for (index, mutation) in Mutation.allCases.enumerated() {
            let seed = try await Task21RealAACSeed.make(
                itemGeneration: 20,
                outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(
                    outputNonce: UInt64(51_100 + index)))
            let publicationBox = FinalReplacementLockedHarness()
            var unexpectedlyVisible: LoopbackHTTPServer?
            do {
                unexpectedlyVisible = try await LoopbackHTTPSessionFactory().start(
                    itemGeneration: 20, now: { 0 }, logger: { _ in },
                    responseFailure: { _, _ in }
                ) { token in
                    let publication = try FinalReplacementPublicationHarness(
                        loopbackSession: token, seed: seed)
                    publicationBox.value = publication
                    let visible = try XCTUnwrap(publication.publisher.visible)
                    var terminalBindings = visible.aacTerminalBindings
                    var timelineMappings = visible.aacTimelineMappings
                    switch mutation {
                    case .missing:
                        terminalBindings.removeAll()
                        timelineMappings.removeAll()
                    case .extra:
                        terminalBindings[99] = try XCTUnwrap(
                            visible.aacTerminalBindings[2])
                        timelineMappings[99] = try XCTUnwrap(
                            visible.aacTimelineMappings[2])
                    case .crossedLifecycle:
                        terminalBindings[2] = crossedSeed.endpointAuthority.terminalBinding
                        timelineMappings[2] = try XCTUnwrap(
                            crossedSeed.endpointAuthority.terminalBinding.timelineMappingReceipt)
                    }
                    let invalid = HLSPublishedSnapshot(
                        publisherIdentity: visible.publisherIdentity,
                        publicationSequence: visible.publicationSequence,
                        participantVector: visible.participantVector,
                        master: visible.master,
                        media: visible.media,
                        coverage: visible.coverage,
                        aacTerminalBindings: terminalBindings,
                        aacTimelineMappings: timelineMappings)
                    return LoopbackPreparedPublication(
                        store: publication.store,
                        declaration: publication.declaration,
                        snapshot: invalid)
                }
                XCTFail("\(mutation)：AAC participant 的 binding/mapping 集合不精确时不得暴露 server")
            } catch {
                XCTAssertEqual(error as? LoopbackHTTPServerError,
                               .invalidConfiguration)
            }
            if let server = unexpectedlyVisible {
                let ticket = server.closeAdmission()
                try? server.drain(cleanupTicket: ticket)
                try? server.retire(cleanupTicket: ticket)
            }
            XCTAssertTrue(try XCTUnwrap(publicationBox.value).store.isClosed)
        }
    }

    func testFinalAC3AuthorityRejectsSameGenerationAcrossOutputLifecycle() async throws {
        try await assertCompressedAuthorityRejectsCrossedLifecycle(codec: .ac3,
                                                                   nonce: 51_150)
    }

    func testFinalEAC3AuthorityRejectsSameGenerationAcrossOutputLifecycle() async throws {
        try await assertCompressedAuthorityRejectsCrossedLifecycle(codec: .eac3,
                                                                   nonce: 51_160)
    }

    func testFinalTimelineFailureIngressTerminatesOnceForCloseRetireAndPublicationFailure()
        async throws {
        let closeLifecycle = AudioServiceLeaseTestHarness.makeLifecycle(
            outputNonce: 51_200)
        let closeFixture = try await FinalReplacementHTTPFixture.start(
            outputLifecycleEpoch: closeLifecycle)
        let closeTicket = closeFixture.server.closeAdmission()
        try closeFixture.server.drain(cleanupTicket: closeTicket)
        try closeFixture.server.retire(cleanupTicket: closeTicket)
        do {
            _ = try await closeFixture.evidenceSource.consumePlayerItemTimelineMapping(
                endpointAuthority: nil,
                itemURL: closeFixture.itemURL,
                item: .init(outputLifecycleEpoch: closeLifecycle, itemGeneration: 20),
                publicationSequence: closeFixture.publicationSequence,
                selection: nil)
            XCTFail("close→retire 必须结束 evidence source 的固定 timeline 槽")
        } catch {
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure,
                           .insufficientCoverage)
        }

        closeFixture.evidenceSource.retirePreparation()

        let responseFailures = LockedEvidenceFailures()
        let failureLifecycle = AudioServiceLeaseTestHarness.makeLifecycle(
            outputNonce: 51_201)
        let failureFixture = try await FinalReplacementHTTPFixture.start(
            outputLifecycleEpoch: failureLifecycle,
            responseFailure: { key, error in
                responseFailures.append((key, error))
            })
        defer { failureFixture.shutdown() }
        let snapshot = try XCTUnwrap(failureFixture.publication.publisher.visible)
        let mediaPlaylistPath = try failureFixture.publication.declaration
            .playlistURI(participantID: 2)
        XCTAssertEqual(try rawRequest(port: failureFixture.server.port,
            target: mediaPlaylistPath).status, 200)
        let key = try XCTUnwrap(snapshot.media[2]?.resources.first)
        let path = try failureFixture.server.path(for: key)
        async let pendingTimeline = failureFixture.evidenceSource
            .consumePlayerItemTimelineMapping(
                endpointAuthority: nil,
                itemURL: failureFixture.itemURL,
                item: .init(outputLifecycleEpoch: failureLifecycle, itemGeneration: 20),
                publicationSequence: failureFixture.publicationSequence,
                selection: nil)
        let sizingLease = try XCTUnwrap(
            failureFixture.publication.store.acquireResponse(
                key, token: failureFixture.server.sessionToken, now: 0))
        let residentByteCount = sizingLease.withUnsafeBytes { $0.count }
        failureFixture.publication.store.release(sizingLease, now: 0)
        XCTAssertGreaterThanOrEqual(residentByteCount, 65)
        for offset in 0..<64 {
            XCTAssertEqual(try rawRequest(port: failureFixture.server.port,
                target: path,
                headers: ["Range": "bytes=\(offset)-\(offset)"]).status, 206)
        }
        XCTAssertEqual(try rawRequest(port: failureFixture.server.port,
            target: path).status, 200)
        XCTAssertTrue(waitUntil { !responseFailures.values.isEmpty })
        do {
            _ = try await pendingTimeline
            XCTFail("publication send terminal 失败必须结束 pending timeline")
        } catch {
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure,
                           .insufficientCoverage)
        }
        XCTAssertEqual(try rawRequest(port: failureFixture.server.port,
            target: path).status, 200)
        do {
            _ = try await failureFixture.evidenceSource.consumePlayerItemTimelineMapping(
                endpointAuthority: nil,
                itemURL: failureFixture.itemURL,
                item: .init(outputLifecycleEpoch: failureLifecycle, itemGeneration: 20),
                publicationSequence: snapshot.publicationSequence,
                selection: nil)
            XCTFail("首个 publication failure 必须保持为单一粘性终态")
        } catch {
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure,
                           .insufficientCoverage)
        }
    }

    func testOriginalServerHookAliasKeepsExactOwnerAfterSourceDeinit() async throws {
        let fixture = try await Task21CompressedLifecycleHTTPFixture.start(
            codec: .ac3, outputLifecycleEpoch: Task19.binding().outputLifecycleEpoch)
        addTeardownBlock { await fixture.shutdownWriter() }
        defer { fixture.shutdown() }
        for kind in LoopbackHTTPServer.TestingEventHookKind.allCases {
            var source: LoopbackAVPlayerPreparationEvidenceSource? =
                try .make(server: fixture.server)
            weak let originalSource = source
            weak let originalOwner = source?.preparationOwner
            // 只复制生产中已安装的原handler别名；不制造替代handler，不作为字节诊断。
            var originalHook: Any? = try XCTUnwrap(fixture.server.installedEventHookAliasForTesting(kind))
            source = nil
            XCTAssertNil(originalSource, "原handler不得反持source形成环：\(kind)")
            XCTAssertNotNil(originalOwner, "排队/在途原handler别名仍占准确owner：\(kind)")
            let successor = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
            XCTAssertThrowsError(try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server),
                                 "两个谱系尚存时第三source在hook副作用前拒绝：\(kind)")
            withExtendedLifetime(originalHook) {}
            originalHook = nil
            XCTAssertNil(originalOwner, "最后原handler别名释放后归还旧准入：\(kind)")
            let next = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
            withExtendedLifetime((successor, next)) {}
        }
    }

    func testFrozenPreparationRejectsThirdOwnerWhileTwoSourcesRetainTheirOwners() async throws {
        let fixture = try await FinalReplacementHTTPFixture.start(
            outputLifecycleEpoch: Task19.binding().outputLifecycleEpoch, itemGeneration: 19)
        defer { fixture.shutdown() }
        // 直接调用真实 throwing 工厂，第三次不能安装任何 source hook。
        func makeSource() throws -> LoopbackAVPlayerPreparationEvidenceSource {
            try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        }
        let first = fixture.evidenceSource
        let second = try makeSource()
        var allocations: [UInt: Int] = [:]
        func record(_ role: String, _ pointer: UnsafeRawPointer, _ bytes: Int) {
            XCTAssertGreaterThan(bytes, 0)
            allocations[UInt(bitPattern: pointer)] = bytes
            print("TASK21_OWNER_STORAGE \(role) identity=\(UInt(bitPattern: pointer)) actual=\(bytes)")
        }
        first.inspectPreparationAllocations(record)
        second.inspectPreparationAllocations(record)
        fixture.server.inspectPreparationHistoryAllocations(record)
        print("TASK21_OWNER_STORAGE 实际初始分配=\(allocations.sorted { $0.key < $1.key }) 合计=\(allocations.values.reduce(0, +))")
        try withExtendedLifetime((first, second)) {
            XCTAssertThrowsError(try makeSource()) { error in
                XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .capacityExceeded)
            }
        }
        try await fixture.serveInitialSelection()
        XCTAssertNotNil(fixture.server.frozenCompletedPublication(
            itemURL: fixture.itemURL, itemGeneration: 19,
            publicationSequence: fixture.publicationSequence,
            preparationOwner: first.preparationOwner))
        XCTAssertTrue(first.preparationOwner.completionIsFrozen)
        allocations.removeAll()
        first.inspectPreparationAllocations(record)
        second.inspectPreparationAllocations(record)
        fixture.server.inspectPreparationHistoryAllocations(record)
        print("TASK21_OWNER_STORAGE 冻结态去重合计=\(allocations.values.reduce(0, +))")
    }

    @MainActor
    func testPreparationBasisAllowsSeekBeforeRemainingGETAndFreezesOnlyAfterLoaded() async throws {
        let lifecycle = Task19.binding().outputLifecycleEpoch
        let fixture = try await Task21CompressedLifecycleHTTPFixture.start(
            codec: .ac3, outputLifecycleEpoch: lifecycle)
        addTeardownBlock { await fixture.shutdownWriter() }
        let source = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        defer { source.retirePreparation(); fixture.shutdown() }
        let item = AVPlayerItemInstanceIdentity(outputLifecycleEpoch: lifecycle, itemGeneration: 20)
        let bundle = try LoopbackAVPlayerPreparationBundle(evidenceSource: source, item: item,
            publicationSequence: fixture.publicationSequence)
        let driver = Review2LoopbackDriver()
        let coordinator = try AVPlayerItemCoordinator(driver: driver, evidenceSource: source)
        try coordinator.install(bundle.request)
        let playlist = try XCTUnwrap(fixture.publication.publisher.visible?.media[2])
        XCTAssertGreaterThan(playlist.resources.count, 1)
        XCTAssertEqual(try rawRequest(port: fixture.server.port, target: fixture.itemURL.path).status, 200)
        for key in playlist.initializationResources {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: fixture.server.path(for: key)).status, 200)
        }
        let initialKeys = try fixture.threeSecondPrefix()
        let terminal = try XCTUnwrap(playlist.resources.last)
        XCTAssertFalse(initialKeys.contains(terminal))
        for key in initialKeys {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: fixture.server.path(for: key)).status, 200)
        }
        XCTAssertTrue(waitUntil {
            fixture.server.currentAudioSelectionCapability(itemGeneration: 20,
                publicationSequence: fixture.publicationSequence) != nil
        })
        XCTAssertFalse(source.preparationOwner.completionIsFrozen)
        var reachedSeek = false
        driver.seekAction = {
            reachedSeek = true
            XCTAssertFalse(source.preparationOwner.completionIsFrozen,
                           "尚未 loaded 时不能发布可增长 completed 视图")
            XCTAssertFalse(fixture.server.completedEvidence(for: terminal)?.isComplete ?? false)
            for key in playlist.resources where !initialKeys.contains(key) {
                XCTAssertEqual(try self.rawRequest(port: fixture.server.port,
                    target: fixture.server.path(for: key)).status, 200)
            }
        }
        let prepared = try await coordinator.prepareCurrentItem()
        XCTAssertTrue(reachedSeek, "已完成三秒选择窗口后，未请求的其余 body 不得阻断合法 seek")
        XCTAssertEqual(prepared.item, item)
        XCTAssertTrue(source.preparationOwner.completionIsFrozen)
        XCTAssertFalse(prepared.coverageDependencies.isEmpty)
        source.inspectPreparationAllocations { role, pointer, bytes in
            print("TASK21_OWNER_STORAGE prepared \(role) identity=\(UInt(bitPattern: pointer)) actual=\(bytes)")
        }
        fixture.server.inspectPreparationHistoryAllocations { role, pointer, bytes in
            print("TASK21_OWNER_STORAGE prepared \(role) identity=\(UInt(bitPattern: pointer)) actual=\(bytes)")
        }
        let basis = try XCTUnwrap(source.preparationPublicationBasis(itemURL: fixture.itemURL,
            item: item, publicationSequence: fixture.publicationSequence))
        for _ in 0..<64 {
            switch try fixture.server.makePlayerItemTimelineMappingAuthority(endpointAuthority: nil,
                completedPublication: basis, itemURL: fixture.itemURL, item: item,
                publicationSequence: fixture.publicationSequence,
                expectedSelection: basis.audioSelectionCapability) {
            case .ready(let mapping): XCTAssertTrue(mapping === prepared.identity.timelineMappingAuthority)
            default: XCTFail("同 owner 重复 timeline 查询必须复用原 authority，不重复制造/消费")
            }
        }
        driver.seekAction = nil
    }

    func testPublishedPartialViewNeverGrowsAndSuccessorOwnerRequiresHistoryHandoff() async throws {
        let lifecycle = Task19.binding().outputLifecycleEpoch
        let fixture = try await Task21CompressedLifecycleHTTPFixture.start(
            codec: .ac3, outputLifecycleEpoch: lifecycle)
        addTeardownBlock { await fixture.shutdownWriter() }
        let first = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        defer { first.retirePreparation(); fixture.shutdown() }
        let playlist = try XCTUnwrap(fixture.publication.publisher.visible?.media[2])
        let initialKeys = try fixture.threeSecondPrefix()
        XCTAssertLessThan(initialKeys.count, playlist.resources.count)
        XCTAssertEqual(try rawRequest(port: fixture.server.port, target: fixture.itemURL.path).status, 200)
        for key in playlist.initializationResources + initialKeys {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: fixture.server.path(for: key)).status, 200)
        }
        let old = try XCTUnwrap(fixture.server.frozenCompletedPublication(itemURL: fixture.itemURL,
            itemGeneration: 20, publicationSequence: fixture.publicationSequence,
            preparationOwner: first.preparationOwner))
        let oldKeys = old.participants[0].completedMedia.map(\.key)
        XCTAssertEqual(oldKeys, initialKeys)
        try await fixture.serveCompletedPublication()
        XCTAssertEqual(old.participants[0].completedMedia.map(\.key), oldKeys)
        let second = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        defer { second.retirePreparation() }
        let item = AVPlayerItemInstanceIdentity(outputLifecycleEpoch: lifecycle, itemGeneration: 20)
        XCTAssertThrowsError(try LoopbackAVPlayerPreparationBundle(evidenceSource: second,
            item: item, publicationSequence: fixture.publicationSequence))
        first.retirePreparation()
        _ = try LoopbackAVPlayerPreparationBundle(evidenceSource: second, item: item,
            publicationSequence: fixture.publicationSequence)
        try await fixture.serveCompletedPublication()
        let successor = try XCTUnwrap(fixture.server.frozenCompletedPublication(itemURL: fixture.itemURL,
            itemGeneration: 20, publicationSequence: fixture.publicationSequence,
            preparationOwner: second.preparationOwner))
        XCTAssertGreaterThan(successor.participants[0].completedMedia.count, oldKeys.count)
        XCTAssertEqual(old.participants[0].completedMedia.map(\.key), oldKeys,
                       "历史退域/交接不能撤销旧 owner 原租约或倒灌完成事实")
    }

    func testOldPlaylistSendSuccessCannotWriteSuccessorHistoryDomain() async throws {
        try await assertOldSendSuccessCannotWriteSuccessorHistoryDomain(.playlist)
    }

    func testOldResourceSendSuccessCannotWriteSuccessorHistoryDomain() async throws {
        try await assertOldSendSuccessCannotWriteSuccessorHistoryDomain(.resource)
    }

    func testLastFrozenMetadataLeaseKeepsOriginalStoreChargesUntilFinalAliasRelease() async throws {
        var fixture: FinalReplacementHTTPFixture? = try await FinalReplacementHTTPFixture.start(
            outputLifecycleEpoch: Task19.binding().outputLifecycleEpoch, itemGeneration: 19)
        let store = try XCTUnwrap(fixture).publication.store
        try await fixture!.serveInitialSelection()
        var evidence = fixture!.server.frozenCompletedPublication(itemURL: fixture!.itemURL,
            itemGeneration: 19, publicationSequence: fixture!.publicationSequence,
            preparationOwner: fixture!.evidenceSource.preparationOwner)
        XCTAssertNotNil(evidence)
        let ownerSlot = try XCTUnwrap(evidence).preparationOwner.slot
        let before = store.preparationLeaseChargeSnapshot(ownerSlot: ownerSlot)
        XCTAssertGreaterThan(before.residentBytes, 0)
        XCTAssertTrue(before.charge.allReservationsRegistered)
        fixture!.shutdown()
        fixture = nil
        let after = store.preparationLeaseChargeSnapshot(ownerSlot: ownerSlot)
        XCTAssertEqual(store.usage.residentBytes, before.residentBytes,
                       "原 store 关闭后，外部 owner 别名必须继续保留同批 body/evidence/map 原费用")
        XCTAssertEqual(Set(after.identities), Set(before.identities))
        XCTAssertEqual(after.charge, before.charge,
                       "检查准确原 reservation 仍登记，不把无关未发布资源的正常退休当作 lease 失效")
        XCTAssertFalse(try XCTUnwrap(evidence).participants[0].completedMedia.isEmpty)
        evidence = nil
        XCTAssertEqual(store.usage.resourceCount, 0,
                       "最后冻结别名释放后才可退原租约、释放 charge 并复用 metadata 槽")
        XCTAssertEqual(store.usage.residentBytes, 0)
    }

    func testOldSelectionAliasesRetainTwoAdmissionLineagesWithoutRetainingOwnerObjects() async throws {
        func detachedSelection() async throws -> LoopbackAudioMediaSelectionCapability {
            var fixture: FinalReplacementHTTPFixture? = try await FinalReplacementHTTPFixture.start(
                outputLifecycleEpoch: Task19.binding().outputLifecycleEpoch, itemGeneration: 19)
            try await fixture!.serveInitialSelection()
            let selection = try XCTUnwrap(fixture!.server.currentAudioSelectionCapability(
                itemGeneration: 19, publicationSequence: fixture!.publicationSequence))
            weak var owner = fixture!.evidenceSource.preparationOwner
            fixture!.shutdown()
            fixture = nil
            XCTAssertNil(owner, "selection 只持原准入slot引用，不得反持owner制造强循环")
            owner = nil
            return selection
        }
        var first: LoopbackAudioMediaSelectionCapability? = try await detachedSelection()
        var second: LoopbackAudioMediaSelectionCapability? = try await detachedSelection()
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        XCTAssertThrowsError(try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)) { error in
            XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .capacityExceeded)
        }
        first = nil
        var successor: LoopbackAVPlayerPreparationEvidenceSource? =
            try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        XCTAssertNotNil(successor)
        successor?.retirePreparation()
        successor = nil
        second = nil
        let next = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        next.retirePreparation()
    }

    func testTwoHistoryRotationsKeepOriginalArenaAndFrozenOwnerMetadataStable() async throws {
        let fixture = try await Task20HTTPFixture.start()
        let source = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        defer { source.retirePreparation(); fixture.shutdown() }
        let initial = try XCTUnwrap(fixture.task19.publisher.visible)
        let deferred = try XCTUnwrap(initial.media[2]?.resources.last)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.masterPath).status, 200)
        for entry in initial.participantVector {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: entry.declaration.playlistURI(participantID: entry.participantID)).status, 200)
            let playlist = try XCTUnwrap(initial.media[entry.participantID])
            for key in playlist.initializationResources + playlist.resources where key != deferred {
                XCTAssertEqual(try rawRequest(port: fixture.server.port,
                    target: fixture.server.path(for: key)).status, 200)
            }
        }
        let itemURL = try XCTUnwrap(URL(string: fixture.server.masterPath,
            relativeTo: fixture.server.baseURL)?.absoluteURL)
        let basis = try XCTUnwrap(fixture.server.preparationPublicationBasis(itemURL: itemURL,
            itemGeneration: 19, publicationSequence: initial.publicationSequence,
            preparationOwner: source.preparationOwner))
        XCTAssertFalse(basis.participants.flatMap { $0.completedMedia.map(\.key) }.contains(deferred))
        try await fixture.task19.offerBoth(count: 1)
        XCTAssertEqual(try fixture.task19.publisher.publish(ticket: fixture.task19.publisher.ticket,
            now: Task19.second), .published)
        let rolled = try XCTUnwrap(fixture.task19.publisher.visible)
        XCTAssertNotEqual(rolled.publicationSequence, initial.publicationSequence)
        XCTAssertTrue(try XCTUnwrap(rolled.media[2]).resources.contains(deferred))
        let audioDeclaration = try XCTUnwrap(rolled.participantVector.first { $0.participantID == 2 }).declaration
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: audioDeclaration.playlistURI(participantID: 2)).status, 200)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.path(for: deferred)).status, 200)
        XCTAssertTrue(basis.participants.flatMap { $0.completedMedia.map(\.key) }.contains(deferred),
                      "冻结前同 sealed resource/原 membership 的跨版本 GET 可以合法幂等汇合")
        let frozen = try XCTUnwrap(fixture.server.frozenCompletedPublication(itemURL: itemURL,
            itemGeneration: 19, publicationSequence: initial.publicationSequence,
            preparationOwner: source.preparationOwner))
        let keys = frozen.participants.flatMap { $0.completedMedia.map(\.key) }
        XCTAssertTrue(keys.contains(deferred))
        func arenaIdentities() -> Set<UInt> {
            var result: Set<UInt> = []
            fixture.server.inspectPreparationHistoryAllocations { role, pointer, _ in
                if role.contains("wrapper或原槽") { result.insert(UInt(bitPattern: pointer)) }
            }
            return result
        }
        let identities = arenaIdentities()
        for iteration in 2...20 {
            try await fixture.task19.offerBoth(count: 1)
            XCTAssertEqual(try fixture.task19.publisher.publish(ticket: fixture.task19.publisher.ticket,
                now: Int64(iteration) * Task19.second), .published)
            let snapshot = try XCTUnwrap(fixture.task19.publisher.visible)
            let playlist = try XCTUnwrap(snapshot.media[2])
            let declaration = try XCTUnwrap(snapshot.participantVector.first { $0.participantID == 2 })
                .declaration
            for path in [fixture.server.masterPath, try declaration.playlistURI(participantID: 2)]
                + (try playlist.resources.map(fixture.server.path(for:))) {
                XCTAssertEqual(try rawRequest(port: fixture.server.port, target: path).status, 200)
            }
            XCTAssertNotNil(fixture.server.currentAudioSelectionCapability(itemGeneration: 19,
                publicationSequence: snapshot.publicationSequence))
            XCTAssertEqual(arenaIdentities(), identities,
                           "九槽滚动必须复用原 allocator identity，不能制造 COW 历史 backing")
            XCTAssertEqual(frozen.participants.flatMap { $0.completedMedia.map(\.key) }, keys)
        }
    }

    func testFourteenthRealSelectionFitsAndFifteenthFailsBeforeRecordAllocation() async throws {
        let failures = LockedEvidenceFailures()
        let fixture = try await Task20HTTPFixture.start(responseFailure: { failures.append(($0, $1)) })
        let source = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        defer { source.retirePreparation(); fixture.shutdown() }
        var selections: [LoopbackAudioMediaSelectionCapability] = []
        for iteration in 0..<15 {
            if iteration > 0 {
                try await fixture.task19.offerBoth(count: 1)
                XCTAssertEqual(try fixture.task19.publisher.publish(ticket: fixture.task19.publisher.ticket,
                    now: Int64(iteration) * Task19.second), .published)
            }
            let snapshot = try XCTUnwrap(fixture.task19.publisher.visible)
            let playlist = try XCTUnwrap(snapshot.media[2])
            let declaration = try XCTUnwrap(snapshot.participantVector.first { $0.participantID == 2 })
                .declaration
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: declaration.playlistURI(participantID: 2)).status, 200)
            for key in playlist.resources {
                XCTAssertEqual(try rawRequest(port: fixture.server.port,
                    target: fixture.server.path(for: key)).status, 200)
            }
            let selection = fixture.server.currentAudioSelectionCapability(itemGeneration: 19,
                publicationSequence: snapshot.publicationSequence)
            if iteration < 14 { selections.append(try XCTUnwrap(selection)) }
            else { XCTAssertNil(selection) }
        }
        XCTAssertEqual(Set(selections.map(ObjectIdentifier.init)).count, 14)
        XCTAssertEqual(failures.values.last?.1, .capacityExceeded)
        for selection in selections {
            let pointer = UnsafeRawPointer(Unmanaged.passUnretained(selection).toOpaque())
            print("TASK21_OWNER_STORAGE owned/真实14 selection identity=\(UInt(bitPattern: pointer)) actual=\(malloc_size(pointer))")
        }
    }

    @MainActor
    func testTwoFourParticipantLineagesAndFourteenSelectionsKeepExactStorageRoots() async throws {
        let first = try await Task20HTTPFixture.start(audioCount: 3)
        let active = try LoopbackAVPlayerPreparationEvidenceSource.make(server: first.server)
        let second = try await Task20HTTPFixture.start(audioCount: 3)
        let dormant = try LoopbackAVPlayerPreparationEvidenceSource.make(server: second.server)
        defer { active.retirePreparation(); dormant.retirePreparation(); first.shutdown(); second.shutdown() }
        XCTAssertTrue(active.preparationOwner.isHistoryActive)
        XCTAssertFalse(dormant.preparationOwner.isHistoryActive)
        XCTAssertThrowsError(try LoopbackAVPlayerPreparationEvidenceSource.make(server: second.server))
        let initial = try XCTUnwrap(first.task19.publisher.visible)
        try serveFullPublication(initial, fixture: first, includeMaster: true)
        let itemURL = try XCTUnwrap(URL(string: first.server.masterPath,
            relativeTo: first.server.baseURL)?.absoluteURL)
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: Task19.binding().outputLifecycleEpoch,
            itemGeneration: 19)
        let maximumLegalRequest = try LoopbackAVPlayerPreparationBundle(
            evidenceSource: active, item: item,
            publicationSequence: initial.publicationSequence).request
        XCTAssertEqual(maximumLegalRequest.audioParticipants.count, 3,
                       "既有边界域合法最大值是三 audio，加 video 共四 participant")
        XCTAssertNil(maximumLegalRequest.audioParticipants.explicitValues,
                     "生产最大 audio 请求必须借冻结 source view，不得重建数组 backing")
        XCTAssertEqual(maximumLegalRequest.itemURL, itemURL)
        let maximumLegalCoordinator = try AVPlayerItemCoordinator(
            driver: Review2LoopbackDriver(), evidenceSource: active)
        XCTAssertNoThrow(try maximumLegalCoordinator.install(maximumLegalRequest),
                         "合法最大三 audio 与生产生成 URL 必须通过 HLS 准入")
        XCTAssertLessThanOrEqual(
            maximumLegalCoordinator.retainedGraphCapacitySnapshot.applicationChargeableBytes,
            AVPlayerRetainedGraphCapacityLedger.maximumBytes)
        XCTAssertLessThanOrEqual(PlaybackResourceContextLedger.shared.chargedBytes,
                                 PlaybackResourceContextLedger.hardBytes,
                                 "最大合法三audio必须同时留在统一resource-context hard内")
        let frozen = try XCTUnwrap(first.server.frozenCompletedPublication(itemURL: itemURL,
            itemGeneration: 19, publicationSequence: initial.publicationSequence,
            preparationOwner: active.preparationOwner))
        let original = frozen.participants.flatMap { $0.completedMedia.map(\.key) }
        var selections = [try XCTUnwrap(frozen.audioSelectionCapability)]
        let participantID = selections[0].participantID
        for iteration in 1...13 {
            try await first.task19.offerBoth(count: 1)
            XCTAssertEqual(try first.task19.publisher.publish(ticket: first.task19.publisher.ticket,
                now: Int64(iteration) * Task19.second), .published)
            let snapshot = try XCTUnwrap(first.task19.publisher.visible)
            let declaration = try XCTUnwrap(snapshot.participantVector.first {
                $0.participantID == participantID
            }).declaration
            let media = try XCTUnwrap(snapshot.media[participantID]).resources
            for path in [try declaration.playlistURI(participantID: participantID)]
                + (try media.map(first.server.path(for:))) {
                XCTAssertEqual(try rawRequest(port: first.server.port, target: path).status, 200)
            }
            if first.server.currentAudioSelectionCapability(itemGeneration: 19,
                publicationSequence: snapshot.publicationSequence) == nil {
                print("SELECTION_MEMBERSHIP_FAILURE \(first.server.preparationSelectionDiagnostics(publicationSequence: snapshot.publicationSequence))")
            }
            selections.append(try XCTUnwrap(first.server.currentAudioSelectionCapability(
                itemGeneration: 19, publicationSequence: snapshot.publicationSequence),
                "selection iteration=\(iteration) retained=\(selections.count) "
                    + "sequence=\(snapshot.publicationSequence) facts=\(first.server.preparationHistoryFactCounts) "
                    + "gets=\(first.server.acceptedGETSnapshot()) aac=\(first.server.aacHTTPMembershipSnapshots) "
                    + "resources=\(PlaybackResourceContextLedger.shared.chargedBytes)"))
        }
        XCTAssertEqual(Set(selections.map(ObjectIdentifier.init)).count, 14)
        XCTAssertEqual(frozen.participants.flatMap { $0.completedMedia.map(\.key) }, original)
        var allocations: [UInt: Int] = [:]
        func record(_ role: String, _ pointer: UnsafeRawPointer, _ bytes: Int) {
            let identity = UInt(bitPattern: pointer)
            if let old = allocations[identity] { XCTAssertEqual(old, bytes) }
            allocations[identity] = bytes
            print("TASK21_OWNER_STORAGE 两谱系14选择 \(role) identity=\(identity) actual=\(bytes)")
        }
        maximumLegalCoordinator.inspectRetainedPreparationRoots(record)
        active.inspectPreparationAllocations(record)
        dormant.inspectPreparationAllocations(record)
        first.server.inspectPreparationHistoryAllocations(record)
        second.server.inspectPreparationHistoryAllocations(record)
        for selection in selections {
            let pointer = UnsafeRawPointer(Unmanaged.passUnretained(selection).toOpaque())
            record("owned/外部原 selection", pointer, malloc_size(pointer))
        }
        print("TASK21_OWNER_STORAGE 两谱系14选择部分根总计=\(allocations.values.reduce(0, +))")
    }

    func testCompletedPublicationAuthorityProjectsFullSocketFactsAndConsumesOnce() async throws {
        let lifecycle = Task19.binding().outputLifecycleEpoch
        let fixture = try await FinalReplacementHTTPFixture.start(
            outputLifecycleEpoch: lifecycle, itemGeneration: 19)
        defer { fixture.shutdown() }
        let snapshot = try XCTUnwrap(fixture.publication.publisher.visible)
        let participantID: UInt64 = 2
        let playlist = try XCTUnwrap(snapshot.media[participantID])
        let declaration = try XCTUnwrap(snapshot.participantVector.first {
            $0.participantID == participantID
        }?.declaration)
        let mediaPlaylistPath = try declaration.playlistURI(participantID: participantID)
        let initializationKey = try XCTUnwrap(playlist.initializationResources.first)
        let mediaKey = try XCTUnwrap(playlist.resources.dropLast().last)
        let map = try XCTUnwrap(fixture.publication.store.decodeCoverageMap(for: mediaKey))
        let requested = try XCTUnwrap(map.samples.first).presentationRange
        let itemURL = fixture.itemURL

        XCTAssertNil(fixture.server.completedPublicationCapability(
            itemURL: itemURL, itemGeneration: 19,
            publicationSequence: snapshot.publicationSequence))
        for path in [mediaPlaylistPath,
                     try fixture.server.path(for: initializationKey),
                     try fixture.server.path(for: mediaKey),
                     try fixture.server.path(for: mediaKey)] {
            XCTAssertEqual(try rawRequest(port: fixture.server.port, target: path).status, 200)
        }

        let capability = try XCTUnwrap(fixture.server.completedPublicationCapability(
            itemURL: itemURL, itemGeneration: 19,
            publicationSequence: snapshot.publicationSequence))
        let evidence = try XCTUnwrap(
            fixture.server.consumeCompletedPublicationCapability(capability))
        XCTAssertEqual(evidence.itemURL, itemURL)
        XCTAssertEqual(evidence.itemGeneration, 19)
        XCTAssertEqual(evidence.publicationSequence, snapshot.publicationSequence)
        XCTAssertFalse(evidence.masterPlaylistCompleted,
                       "direct audio-only publication 不需要伪造 master GET")
        XCTAssertEqual(evidence.participants.filter { $0.mediaType == .audio }.map(\.renditionIdentity),
                       [.init(rawValue: participantID)])
        let participant = try XCTUnwrap(evidence.participants.first {
            $0.participantID == participantID
        })
        XCTAssertEqual(participant.renditionIdentity, .init(rawValue: participantID))
        guard case .audio = participant.mediaType else {
            return XCTFail("participant 必须保留冻结的 audio media type")
        }
        XCTAssertEqual(participant.mediaPlaylistSnapshotIdentity, playlist.identity)
        XCTAssertEqual(participant.mediaPlaylistVersion, playlist.version)
        XCTAssertTrue(participant.containsInitializationBacking(
            try XCTUnwrap(fixture.server.completedEvidence(for: initializationKey)?.resourceIdentity)))
        XCTAssertEqual(Set(participant.completedMedia.map(\.key)), [mediaKey],
                       "重复完整 GET 的 lease facts 必须归属同一 sealed resource")
        XCTAssertEqual(Set(participant.completedMedia.map(\.backingIdentity)).count, 1,
                       "重复响应不能伪造第二份 backing")
        XCTAssertEqual(participant.completedMedia.first?.key, mediaKey)
        XCTAssertEqual(participant.completedMedia.first?.backingIdentity,
                       fixture.server.completedEvidence(for: mediaKey)?.resourceIdentity)

        XCTAssertNil(evidence.audioSelectionCapability,
                     "一个不足三秒的真实 body 不能预支 selection")
        try fixture.rotatePreparationHistory()
        try await fixture.serveInitialSelection()
        XCTAssertEqual(Set(participant.completedMedia.map(\.key)), [mediaKey],
                       "后继真实 GET 不得使已签发的旧 completed view 增长")
        XCTAssertNil(evidence.audioSelectionCapability,
                     "旧 owner 的冻结 nil selection 不得被后继改写")
        let timelineCapability = try XCTUnwrap(
            fixture.server.completedPublicationCapability(
                itemURL: itemURL, itemGeneration: 19,
                publicationSequence: snapshot.publicationSequence))
        let timelinePublication = try XCTUnwrap(
            fixture.server.consumeCompletedPublicationCapability(timelineCapability))
        let timelineSelection = try XCTUnwrap(
            timelinePublication.audioSelectionCapability)
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: lifecycle, itemGeneration: 19)
        let timelineAuthority: PlayerItemTimelineMappingAuthority
        switch try fixture.server.makePlayerItemTimelineMappingAuthority(
            endpointAuthority: fixture.publication.endpointAuthority,
            completedPublication: timelinePublication,
            itemURL: itemURL,
            item: item,
            publicationSequence: snapshot.publicationSequence,
            expectedSelection: timelineSelection) {
        case .ready(let value): timelineAuthority = value
        case .waitingForSelection, .invalid:
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        let context = Self.makeCoverageContext(rendition: participantID, nonce: 31_000,
            timeline: timelineAuthority, selectionCapability: timelineSelection)
        let effectiveOffset = try timelineAuthority.writtenEffectiveBase.subtracting(
            timelineAuthority.writtenPhysicalBase)
        let effectiveRequested = try FMP4PresentationRange(
            start: requested.start.adding(effectiveOffset),
            duration: requested.duration)
        let coverage = try XCTUnwrap(fixture.server.verifiedCoverage(
            using: timelinePublication, context: context,
            requested: effectiveRequested))
        XCTAssertEqual(coverage.renditionIdentity, .init(rawValue: participantID))
        XCTAssertEqual(coverage.itemGeneration, 19)
        XCTAssertNil(fixture.server.consumeCompletedPublicationCapability(capability),
                     "opaque publication capability 必须只能消费一次")
    }

    func testCompletedPublicationAuthorityRejectsPrecountHeadPartialFailureOldAndCrossServer()
        async throws {
        try await LoopbackHTTPTestingCapability.withCapability { testingCapability in
            for mutation in Task21LoopbackCompletionMutation.allCases {
                let configuration: LoopbackHTTPTestingConfiguration?
                switch mutation {
                case .acceptedBeforeTerminal:
                    configuration = LoopbackHTTPTestingConfiguration(
                        capability: testingCapability, pauseBeforeBodySend: true)
                case .failedSend:
                    configuration = LoopbackHTTPTestingConfiguration(
                        capability: testingCapability, bodyChunkBytes: 16,
                        failAfterSuccessfulBodyChunks: 1)
                case .head, .partialRange:
                    configuration = nil
                }
                let fixture = try await Task20HTTPFixture.start(testing: configuration)
                try fixture.beginPreparationHistory()
                let snapshot = try XCTUnwrap(fixture.task19.publisher.visible)
                let participantID: UInt64 = 2
                let playlist = try XCTUnwrap(snapshot.media[participantID])
                let declaration = try XCTUnwrap(snapshot.participantVector.first {
                    $0.participantID == participantID
                }?.declaration)
                let itemURL = try XCTUnwrap(URL(string: fixture.server.masterPath,
                    relativeTo: fixture.server.baseURL)?.absoluteURL)
                let mediaPath = try fixture.server.path(for: XCTUnwrap(playlist.resources.first))

                XCTAssertEqual(try rawRequest(port: fixture.server.port,
                    target: fixture.server.masterPath).status, 200, "\(mutation)")
                XCTAssertEqual(try rawRequest(port: fixture.server.port,
                    target: declaration.playlistURI(participantID: participantID)).status,
                    200, "\(mutation)")
                if mutation != .acceptedBeforeTerminal {
                    XCTAssertEqual(try rawRequest(port: fixture.server.port,
                        target: fixture.server.path(for:
                            XCTUnwrap(playlist.initializationResources.first))).status,
                        200, "\(mutation)")
                }
                switch mutation {
                case .acceptedBeforeTerminal:
                    let client = try ConnectedSocket(port: fixture.server.port)
                    try client.sendOnly("GET \(mediaPath) HTTP/1.1\r\nHost: 127.0.0.1:\(fixture.server.port)\r\nConnection: close\r\n\r\n")
                    XCTAssertTrue(waitUntil {
                        fixture.server.acceptedGETSnapshot().mediaCount == 1
                    })
                    XCTAssertNil(fixture.server.completedPublicationCapability(
                        itemURL: itemURL, itemGeneration: 19,
                        publicationSequence: snapshot.publicationSequence), "\(mutation)")
                    client.reset()
                case .head:
                    XCTAssertEqual(try rawRequest(port: fixture.server.port, method: "HEAD",
                        target: mediaPath).status, 200)
                case .partialRange:
                    XCTAssertEqual(try rawRequest(port: fixture.server.port, target: mediaPath,
                        headers: ["Range": "bytes=0-0"]).status, 206)
                case .failedSend:
                    XCTAssertEqual(try rawRequest(port: fixture.server.port,
                        target: mediaPath).status, 200)
                }
                XCTAssertNil(fixture.server.completedPublicationCapability(
                    itemURL: itemURL, itemGeneration: 19,
                    publicationSequence: snapshot.publicationSequence), "\(mutation)")
                fixture.shutdown()
            }

            let first = try await Task20HTTPFixture.start()
            try first.beginPreparationHistory()
            let second = try await Task20HTTPFixture.start()
            defer { first.shutdown(); second.shutdown() }
            let snapshot = try XCTUnwrap(first.task19.publisher.visible)
            let participantID: UInt64 = 2
            let playlist = try XCTUnwrap(snapshot.media[participantID])
            let declaration = try XCTUnwrap(snapshot.participantVector.first {
                $0.participantID == participantID
            }?.declaration)
            let itemURL = try XCTUnwrap(URL(string: first.server.masterPath,
                relativeTo: first.server.baseURL)?.absoluteURL)
            for path in [first.server.masterPath,
                         try declaration.playlistURI(participantID: participantID),
                         try first.server.path(for: XCTUnwrap(playlist.initializationResources.first)),
                         try first.server.path(for: XCTUnwrap(playlist.resources.first))] {
                XCTAssertEqual(try rawRequest(port: first.server.port, target: path).status, 200)
            }
            try serveParticipant(1, snapshot: snapshot, fixture: first)
            XCTAssertNil(first.server.completedPublicationCapability(
                itemURL: itemURL, itemGeneration: 19,
                publicationSequence: snapshot.publicationSequence + 1),
                "旧 publicationSequence 不得取得 capability")
            let capability = try XCTUnwrap(first.server.completedPublicationCapability(
                itemURL: itemURL, itemGeneration: 19,
                publicationSequence: snapshot.publicationSequence))
            XCTAssertNil(second.server.consumeCompletedPublicationCapability(capability),
                         "另一 server 不得消费 response authority")
            XCTAssertNotNil(first.server.consumeCompletedPublicationCapability(capability))
            XCTAssertNil(first.server.consumeCompletedPublicationCapability(capability))
        }
    }

    @MainActor
    func testSuccessfulSendTerminalIngressInvalidatesActiveAuthorityAndEmitsOneReprepare()
        async throws {
        let harness = try await Review2LoopbackCoordinatorHarness.makeFinal(enablesReplacement: true)
        defer { harness.driver.releasePauseCompletion(); harness.shutdownReplacement() }
        let server = try XCTUnwrap(harness.finalServer)
        let first = try XCTUnwrap(harness.finalSnapshot)
        let originalB = try XCTUnwrap(first.media[4])
        let originalBDeclaration = try XCTUnwrap(first.participantVector.first {
            $0.participantID == 4
        }?.declaration)
        // Advertise B under N without completing any B media. Its later body
        // terminals must remain attributable to the installed N authority.
        XCTAssertEqual(try rawRequest(port: server.port,
            target: originalBDeclaration.playlistURI(participantID: 4)).status, 200)
        for key in originalB.initializationResources {
            XCTAssertEqual(try rawRequest(port: server.port,
                target: server.path(for: key)).status, 200)
        }
        XCTAssertEqual(try rawRequest(port: server.port, target: server.masterPath).status, 200)
        try serveParticipant(1, snapshot: first, server: server)
        try serveParticipant(2, snapshot: first, server: server)
        try await harness.prepareAndActivate()
        XCTAssertEqual(harness.coordinator.phase, .playing)
        XCTAssertEqual(harness.driver.playCallCount, 1)
        let originalSelection = try XCTUnwrap(server.currentAudioSelectionCapability(
            itemGeneration: 19, publicationSequence: first.publicationSequence))
        XCTAssertEqual(originalSelection.publicationSequence, first.publicationSequence)
        XCTAssertEqual(originalSelection.renditionIdentity, .init(rawValue: 2))
        let originalItem = try XCTUnwrap(harness.currentItemIdentity)

        let second = try harness.advanceFinalPublication()
        XCTAssertGreaterThan(second.publicationSequence, first.publicationSequence)
        XCTAssertEqual(try rawRequest(port: server.port, target: server.masterPath).status, 200)
        try serveParticipant(1, snapshot: second, server: server)
        try serveParticipant(2, snapshot: second, server: server)
        XCTAssertTrue(waitUntil { server.usage.activeResponses == 0 })
        let rolledSelection = try XCTUnwrap(server.currentAudioSelectionCapability(
            itemGeneration: 19, publicationSequence: second.publicationSequence))
        XCTAssertEqual(rolledSelection.publicationSequence, second.publicationSequence)
        XCTAssertEqual(rolledSelection.renditionIdentity, .init(rawValue: 2))
        XCTAssertFalse(rolledSelection === originalSelection)
        XCTAssertTrue(server.currentAudioSelectionCapability(
            itemGeneration: 19, publicationSequence: first.publicationSequence) === originalSelection)
        // Reading phase drains the production relay. A complete ordinary N+1
        // rollover must not invalidate the immutable prepared selection from N.
        XCTAssertEqual(harness.coordinator.phase, .playing)
        XCTAssertEqual(harness.currentItemIdentity, originalItem)
        XCTAssertEqual(harness.coordinator.selectedRenditions, [.init(rawValue: 2)])
        XCTAssertEqual(harness.coordinator.invalidationCount, 0)
        XCTAssertEqual(harness.coordinator.stopTaskCount, 0)
        XCTAssertFalse(harness.hasRegisteredSuspend)
        XCTAssertEqual(harness.driver.playCallCount, 1)

        let conflictingKey = try XCTUnwrap(originalB.resources.last)
        let conflictingPath = try server.path(for: conflictingKey)
        let conflictingURL = try XCTUnwrap(URL(string: conflictingPath,
            relativeTo: server.baseURL)?.absoluteURL)
        XCTAssertEqual(server.classifyAccessLogURI(conflictingURL,
            itemGeneration: 19, publicationSequence: first.publicationSequence,
            selected: .init(rawValue: 2)), .conflicting,
            "N 的真实 B resource 必须仍属于 retained advertised authority")
        XCTAssertFalse(server.completedEvidence(for: conflictingKey)?.isComplete ?? false)
        harness.driver.holdPauseCompletion = true
        for key in originalB.resources {
            XCTAssertEqual(try rawRequest(port: server.port,
                target: server.path(for: key)).status, 200)
        }
        let conflictSelection = try XCTUnwrap(server.currentAudioSelectionCapability(
            itemGeneration: 19, publicationSequence: first.publicationSequence))
        XCTAssertEqual(conflictSelection.publicationSequence, first.publicationSequence)
        XCTAssertEqual(conflictSelection.renditionIdentity, .init(rawValue: 4))
        XCTAssertFalse(conflictSelection === originalSelection)
        XCTAssertTrue(server.currentAudioSelectionCapability(
            itemGeneration: 19, publicationSequence: second.publicationSequence) === rolledSelection,
            "B terminal 必须精确归属 N，不能误写为 N+1 的选择")
        for _ in 0..<80 {
            XCTAssertEqual(try rawRequest(port: server.port, target: conflictingPath).status, 200)
        }
        let stopped = await waitUntilOnMainActor {
            harness.coordinator.phase == .stopping && harness.hasRegisteredSuspend
                && harness.driver.hasHeldPauseCompletion
        }
        XCTAssertTrue(stopped, "N 的真实 B success terminal 必须自动撤销原 A readiness/activation")
        XCTAssertEqual(harness.coordinator.invalidationCount, 1)
        XCTAssertEqual(harness.coordinator.stopTaskCount, 1)
        XCTAssertEqual(harness.backendRetireCount, 0)
        XCTAssertEqual(harness.backendReprepareCount, 0)
        XCTAssertEqual(harness.driver.rate, 0)
        XCTAssertEqual(harness.driver.playCallCount, 1,
                       "Registry quiescence 完成前不能产生新的正 rate")
        harness.driver.releasePauseCompletion()
        let reprepared = await waitUntilOnMainActor(timeout: .seconds(8)) {
            harness.currentItemGeneration == 20 && harness.coordinator.phase == .authorized
                && harness.driver.playCallCount == 2
        }
        XCTAssertTrue(reprepared, harness.backendErrorDescription)
        XCTAssertEqual(harness.backendReprepareCount, 1)
        XCTAssertEqual(harness.backendRetireCount, 1)
        XCTAssertEqual(harness.coordinator.invalidationCount, 1)
        XCTAssertEqual(harness.coordinator.stopTaskCount, 1)
        XCTAssertEqual(harness.driver.playCallCount, 2)
    }

    func testPublicationAuthorityBindsActualServedVersionBeforeFirstGETAndAcrossHorizon()
        async throws {
        do {
            let beforeFirstGET = try await Task20HTTPFixture.start()
            try beforeFirstGET.beginPreparationHistory()
            defer { beforeFirstGET.shutdown() }
            try await beforeFirstGET.task19.offerBoth(count: 1)
            XCTAssertEqual(try beforeFirstGET.task19.publisher.publish(
                ticket: beforeFirstGET.task19.publisher.ticket,
                now: Task19.second), .published)
            let advanced = try XCTUnwrap(beforeFirstGET.task19.publisher.visible)
            try serveFullPublication(advanced, fixture: beforeFirstGET, includeMaster: true)
            let advancedURL = try masterURL(for: beforeFirstGET)
            let advancedEvidence = try consumePublication(
                fixture: beforeFirstGET, itemURL: advancedURL, snapshot: advanced)
            for entry in advanced.participantVector {
                let served = try XCTUnwrap(advancedEvidence.participants.first {
                    $0.participantID == entry.participantID
                })
                let playlist = try XCTUnwrap(advanced.media[entry.participantID])
                XCTAssertEqual(served.mediaPlaylistSnapshotIdentity, playlist.identity)
                XCTAssertEqual(served.mediaPlaylistVersion, playlist.version)
            }
        }

        let duringPlayback = try await Task20HTTPFixture.start()
        try duringPlayback.beginPreparationHistory()
        defer { duringPlayback.shutdown() }
        let first = try XCTUnwrap(duringPlayback.task19.publisher.visible)
        try serveFullPublication(first, fixture: duringPlayback, includeMaster: true)
        let itemURL = try masterURL(for: duringPlayback)
        let firstEvidence = try consumePublication(
            fixture: duringPlayback, itemURL: itemURL, snapshot: first)
        let oldAudioKey = try XCTUnwrap(first.media[2]?.resources.first)

        try await duringPlayback.task19.offerBoth(count: 1)
        XCTAssertEqual(try duringPlayback.task19.publisher.publish(
            ticket: duringPlayback.task19.publisher.ticket,
            now: Task19.second), .published)
        let second = try XCTUnwrap(duringPlayback.task19.publisher.visible)
        duringPlayback.retirePreparationHistory()
        try duringPlayback.beginPreparationHistory()
        try serveFullPublication(second, fixture: duringPlayback, includeMaster: true)
        let secondEvidence = try consumePublication(
            fixture: duringPlayback, itemURL: itemURL, snapshot: second)
        let newAudioKey = try XCTUnwrap(second.media[2]?.resources.last)
        XCTAssertTrue(secondEvidence.participants.first(where: {
            $0.participantID == 2
        })?.completedMedia.contains(where: { $0.key == newAudioKey }) == true,
        "新窗口真实响应必须进入对应版本 authority")

        XCTAssertEqual(try rawRequest(port: duringPlayback.server.port,
            target: duringPlayback.server.path(for: oldAudioKey)).status, 200,
            "availability horizon 内旧版本 backing 必须仍由同一 server 服务")
        XCTAssertTrue(firstEvidence.participants.first(where: {
            $0.participantID == 2
        })?.completedMedia.contains(where: { $0.key == oldAudioKey }) == true,
        "旧版本 authority 必须保持其实际完成的 media fact")
        XCTAssertNotEqual(
            try XCTUnwrap(firstEvidence.participants.first { $0.participantID == 2 })
                .mediaPlaylistSnapshotIdentity,
            try XCTUnwrap(secondEvidence.participants.first { $0.participantID == 2 })
                .mediaPlaylistSnapshotIdentity)
    }

    func testSixtyFourPartialResponsesUnionToReadinessButHeadFailureAndGapDoNot()
        async throws {
        let completeFailures = LockedEvidenceFailures()
        let complete = try await Task20HTTPFixture.start(responseFailure: {
            completeFailures.append(($0, $1))
        })
        var completeSource: LoopbackAVPlayerPreparationEvidenceSource? = try .make(
            server: complete.server)
        defer {
            completeSource?.retirePreparation()
            complete.shutdown()
        }
        let snapshot = try XCTUnwrap(complete.task19.publisher.visible)
        let audioPlaylist = try XCTUnwrap(snapshot.media[2])
        let declaration = try XCTUnwrap(snapshot.participantVector.first {
            $0.participantID == 2
        }?.declaration)
        let playlistPath = try declaration.playlistURI(participantID: 2)
        let directURL = try XCTUnwrap(URL(string: playlistPath,
                                         relativeTo: complete.server.baseURL)?.absoluteURL)
        let initializationKey = try XCTUnwrap(audioPlaylist.initializationResources.first)
        let mediaKey = try XCTUnwrap(audioPlaylist.resources.first)
        XCTAssertEqual(try rawRequest(port: complete.server.port,
                                      target: playlistPath).status, 200)
        XCTAssertEqual(try rawRequest(port: complete.server.port,
                                      target: try complete.server.path(for: initializationKey)).status, 200)
        let mediaPath = try complete.server.path(for: mediaKey)
        let mediaLength = try complete.resourceBytes(mediaKey).count
        let ranges = Self.partition(0..<mediaLength, count: 64)
        XCTAssertEqual(ranges.count, 64)
        for range in ranges {
            let reply = try rawRequest(port: complete.server.port, target: mediaPath,
                headers: ["Range": "bytes=\(range.lowerBound)-\(range.upperBound - 1)"])
            XCTAssertEqual(reply.status, 206)
            XCTAssertEqual(reply.body.count, range.count)
        }
        XCTAssertEqual(complete.server.completedEvidence(for: mediaKey)?.uniqueResponseCount, 64)
        XCTAssertTrue(complete.server.completedEvidence(for: mediaKey)?.isComplete == true)
        let compactedFacts = complete.server.preparationHistoryFactCounts
        XCTAssertEqual(compactedFacts.authorities, 1)
        XCTAssertEqual(compactedFacts.participants, 1)
        XCTAssertEqual(compactedFacts.playlists, 1)
        XCTAssertEqual(compactedFacts.resources, 2,
                       "64段range明细归约后必须保留init与completed media各一个slot锚")
        let completedCapability = try XCTUnwrap(
            complete.server.completedPublicationCapability(
                itemURL: directURL, itemGeneration: 19,
                publicationSequence: snapshot.publicationSequence))
        for key in audioPlaylist.resources.dropFirst() {
            XCTAssertEqual(try rawRequest(
                port: complete.server.port,
                target: try complete.server.path(for: key)).status, 200)
        }
        let publicationMembership = try XCTUnwrap(
            complete.task19.publisher.aacPublicationMembershipSnapshots[2])
        let httpMembership = try XCTUnwrap(
            complete.server.aacHTTPMembershipSnapshots[2])
        XCTAssertEqual(httpMembership.count, 6)
        XCTAssertNotEqual(httpMembership.digest, publicationMembership.digest,
                          "HTTP子集摘要必须与publisher全流有序摘要域分隔")
        let completedPublication = try XCTUnwrap(
            complete.server.consumeCompletedPublicationCapability(completedCapability))
        XCTAssertEqual(try rawRequest(port: complete.server.port,
            target: mediaPath).status, 200)
        XCTAssertEqual(complete.server.aacHTTPMembershipSnapshots[2]?.count, 6,
                       "重复完整GET不得重复累计")
        XCTAssertTrue(waitUntil { !completeFailures.values.isEmpty })
        XCTAssertEqual(completeFailures.values.last?.0, mediaKey)
        XCTAssertEqual(completeFailures.values.last?.1, .capacityExceeded,
                       "同一sealed对象第65个不同response identity必须触发硬上限")
        XCTAssertEqual(complete.server.completedEvidence(for: mediaKey)?.uniqueResponseCount, 64)
        XCTAssertEqual(complete.server.completedEvidence(for: mediaKey)?.evidence, .capacityExceeded,
                       "member去重不能清空或恢复response evidence的吸收态失败")
        XCTAssertEqual(completedPublication.publicationSequence,
                       snapshot.publicationSequence,
                       "第65个response失败不能篡改此前已签发并消费的不可变authority")
        completeSource?.retirePreparation()
        completeSource = nil
        completeSource = try .make(server: complete.server)
        let alreadyServedKey = try XCTUnwrap(audioPlaylist.resources.last)
        XCTAssertEqual(try rawRequest(
            port: complete.server.port,
            target: try complete.server.path(for: alreadyServedKey)).status, 200)
        XCTAssertEqual(complete.server.aacHTTPMembershipSnapshots[2]?.count, 6,
                       "preparation history更替不得清空server/rendition聚合或重计资源claim")
        completeSource?.retirePreparation()
        completeSource = nil

        let incomplete = try await Task20HTTPFixture.start()
        var incompleteSource: LoopbackAVPlayerPreparationEvidenceSource? = try .make(
            server: incomplete.server)
        defer {
            incompleteSource?.retirePreparation()
            incomplete.shutdown()
        }
        let incompleteSnapshot = try XCTUnwrap(incomplete.task19.publisher.visible)
        let incompletePlaylist = try XCTUnwrap(incompleteSnapshot.media[2])
        let incompleteDeclaration = try XCTUnwrap(incompleteSnapshot.participantVector.first {
            $0.participantID == 2
        }?.declaration)
        let incompletePlaylistPath = try incompleteDeclaration.playlistURI(participantID: 2)
        let incompleteURL = try XCTUnwrap(URL(string: incompletePlaylistPath,
            relativeTo: incomplete.server.baseURL)?.absoluteURL)
        let incompleteInit = try XCTUnwrap(incompletePlaylist.initializationResources.first)
        let incompleteMedia = try XCTUnwrap(incompletePlaylist.resources.first)
        XCTAssertEqual(try rawRequest(port: incomplete.server.port,
                                      target: incompletePlaylistPath).status, 200)
        XCTAssertEqual(try rawRequest(port: incomplete.server.port,
            target: try incomplete.server.path(for: incompleteInit)).status, 200)
        let incompletePath = try incomplete.server.path(for: incompleteMedia)
        XCTAssertEqual(try rawRequest(port: incomplete.server.port, method: "HEAD",
                                      target: incompletePath).status, 200)
        let incompleteLength = try incomplete.resourceBytes(incompleteMedia).count
        for range in Self.partition(0..<incompleteLength, count: 64).dropLast() {
            XCTAssertEqual(try rawRequest(port: incomplete.server.port,
                target: incompletePath,
                headers: ["Range": "bytes=\(range.lowerBound)-\(range.upperBound - 1)"]).status,
                206)
        }
        XCTAssertFalse(incomplete.server.completedEvidence(for: incompleteMedia)?.isComplete == true)
        XCTAssertNil(incomplete.server.completedPublicationCapability(
            itemURL: incompleteURL, itemGeneration: 19,
            publicationSequence: incompleteSnapshot.publicationSequence),
            "HEAD 与留有 byte gap 的 206 union 都不能形成 readiness")
        incompleteSource?.retirePreparation()
        incompleteSource = nil

        try await LoopbackHTTPTestingCapability.withCapability { capability in
            let failed = try await Task20HTTPFixture.start(testing:
                LoopbackHTTPTestingConfiguration(capability: capability,
                    bodyChunkBytes: 16, failAfterSuccessfulBodyChunks: 1))
            let failedSource: LoopbackAVPlayerPreparationEvidenceSource? = try .make(
                server: failed.server)
            defer {
                failedSource?.retirePreparation()
                failed.shutdown()
            }
            let failedSnapshot = try XCTUnwrap(failed.task19.publisher.visible)
            let failedPlaylist = try XCTUnwrap(failedSnapshot.media[2])
            let failedDeclaration = try XCTUnwrap(failedSnapshot.participantVector.first {
                $0.participantID == 2
            }?.declaration)
            let failedPlaylistPath = try failedDeclaration.playlistURI(participantID: 2)
            let failedURL = try XCTUnwrap(URL(string: failedPlaylistPath,
                relativeTo: failed.server.baseURL)?.absoluteURL)
            XCTAssertEqual(try rawRequest(port: failed.server.port,
                                          target: failedPlaylistPath).status, 200)
            let failedMedia = try XCTUnwrap(failedPlaylist.resources.first)
            XCTAssertEqual(try rawRequest(port: failed.server.port,
                target: try failed.server.path(for: failedMedia)).status, 200)
            XCTAssertNil(failed.server.completedPublicationCapability(
                itemURL: failedURL, itemGeneration: 19,
                publicationSequence: failedSnapshot.publicationSequence),
                "发送失败不得贡献 union 或 readiness")
        }
    }

    func testRealLoopbackSelectionSlotClassifiesUnboundBoundConflictAndInvalidLocalResource()
        async throws {
        // classifier 的 route map 与 request 必须都来自同一 frozen server。
        // participant 2/3 保持真实 AAC writer binding，不能改声明冒充 EAC3。
        let fixture = try await Task20HTTPFixture.start(audioCount: 3)
        let source = try fixture.beginPreparationHistory()
        defer { fixture.shutdown() }
        let snapshot = try XCTUnwrap(fixture.task19.publisher.visible)
        try serveFullPublication(snapshot, fixture: fixture, includeMaster: true)
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: Task19.binding().outputLifecycleEpoch,
                                                itemGeneration: 19)
        let request = try fixture.server.makeAVPlayerPreparationRequest(
            item: item, publicationSequence: snapshot.publicationSequence)
        let aPath = try XCTUnwrap(snapshot.participantVector.first {
            $0.participantID == 2
        }?.declaration.playlistURI(participantID: 2))
        let bPath = try XCTUnwrap(snapshot.participantVector.first {
            $0.participantID == 3
        }?.declaration.playlistURI(participantID: 3))
        XCTAssertEqual(try rawRequest(port: fixture.server.port, target: aPath).status, 200)
        XCTAssertEqual(try rawRequest(port: fixture.server.port, target: bPath).status, 200)
        let aURL = try XCTUnwrap(URL(string: aPath, relativeTo: fixture.server.baseURL)?.absoluteURL)
        let bURL = try XCTUnwrap(URL(string: bPath, relativeTo: fixture.server.baseURL)?.absoluteURL)

        XCTAssertEqual(source.classifyAccessLogURI(aURL,
            itemURL: request.itemURL, item: request.item,
            publicationSequence: request.publicationSequence, selected: nil),
                       .unrelated,
                       "未绑定 slot 的合法广告 URI 只能是 uninformative，不能抢先制造 conflict")
        XCTAssertEqual(source.classifyAccessLogURI(aURL,
            itemURL: request.itemURL, item: request.item,
            publicationSequence: request.publicationSequence,
            selected: .init(rawValue: 2)),
                       .matching)
        XCTAssertEqual(source.classifyAccessLogURI(bURL,
            itemURL: request.itemURL, item: request.item,
            publicationSequence: request.publicationSequence,
            selected: .init(rawValue: 2)),
                       .conflicting)
        let invalid = URL(string: "http://127.0.0.1:\(fixture.server.port)/v1/wrong/19/audio/2/index.m3u8")!
        XCTAssertEqual(source.classifyAccessLogURI(invalid,
            itemURL: request.itemURL, item: request.item,
            publicationSequence: request.publicationSequence,
            selected: .init(rawValue: 2)),
                       .invalidLocalResource)
    }

    @MainActor
    func testConflictingRenditionTerminalAutomaticallyRunsOneRegistryStopAndReprepare()
        async throws {
        let harness = try await Review2LoopbackCoordinatorHarness.makeFinal(enablesReplacement: true)
        defer { harness.driver.releasePauseCompletion(); harness.shutdownReplacement() }
        let server = try XCTUnwrap(harness.finalServer)
        let snapshot = try XCTUnwrap(harness.finalSnapshot)
        XCTAssertEqual(try rawRequest(port: server.port, target: server.masterPath).status, 200)
        try serveParticipant(1, snapshot: snapshot, server: server)
        try serveParticipant(2, snapshot: snapshot, server: server)
        try await harness.prepareAndActivate()
        XCTAssertEqual(harness.coordinator.phase, .playing)
        harness.driver.holdPauseCompletion = true

        for _ in 0..<8 { try serveParticipant(4, snapshot: snapshot, server: server) }
        let stopped = await waitUntilOnMainActor {
            harness.coordinator.phase == .stopping && harness.hasRegisteredSuspend
        }
        XCTAssertTrue(stopped, "真实 B body terminal 必须经 Registry 单飞 stop")
        XCTAssertEqual(harness.coordinator.invalidationCount, 1)
        XCTAssertEqual(harness.coordinator.stopTaskCount, 1)
        XCTAssertEqual(harness.driver.playCallCount, 1)
        harness.driver.releasePauseCompletion()
        let reprepared = await waitUntilOnMainActor(timeout: .seconds(8)) {
            harness.currentItemGeneration == 20 && harness.coordinator.phase == .authorized
        }
        XCTAssertTrue(reprepared, harness.backendErrorDescription)
        XCTAssertEqual(harness.backendReprepareCount, 1)
        XCTAssertEqual(harness.backendRetireCount, 1)
    }

    func testPublicationAuthorityCASNeverRegressesAcrossLiveHorizon() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let events = LockedInts()
        let evidence = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        evidence.installCompletedPublicationEventHandler { sequence in
            events.append(Int(sequence))
        }
        let first = try XCTUnwrap(fixture.task19.publisher.visible)
        try serveFullPublication(first, fixture: fixture, includeMaster: true)
        let firstAudio = try XCTUnwrap(first.media[2]?.resources.first)

        try await fixture.task19.offerBoth(count: 1)
        XCTAssertEqual(try fixture.task19.publisher.publish(
            ticket: fixture.task19.publisher.ticket, now: Task19.second), .published)
        let second = try XCTUnwrap(fixture.task19.publisher.visible)
        try serveFullPublication(second, fixture: fixture, includeMaster: true)
        try await fixture.task19.offerBoth(count: 1)
        XCTAssertEqual(try fixture.task19.publisher.publish(
            ticket: fixture.task19.publisher.ticket, now: Task19.second * 2), .published)
        let third = try XCTUnwrap(fixture.task19.publisher.visible)
        try serveFullPublication(third, fixture: fixture, includeMaster: true)

        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: try fixture.server.path(for: firstAudio)).status, 200,
            "availability horizon 内旧 backing 仍应可服务")
        XCTAssertTrue(waitUntil { events.values.count >= 3 })
        XCTAssertEqual(events.values, events.values.sorted(),
                       "旧 horizon terminal 不能让 max-CAS 从 N 回退到 N-1")
        let latest = evidence.consumeLatestCompletedPublication(itemURL: try masterURL(for: fixture),
            item: .init(outputLifecycleEpoch:
                AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 23_502),
                itemGeneration: 19))
        XCTAssertEqual(latest?.publicationSequence, third.publicationSequence)
    }

    func testFinalAudioMediaTerminalSignsSelectionCapabilityAndPlaylistCannotSelectOrInvalidateIt()
        async throws {
        let lifecycle = AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 42_001)
        let fixture = try await FinalReview2InitialHTTPFixture.start(
            outputLifecycleEpoch: lifecycle)
        defer { fixture.shutdown() }
        let snapshot = fixture.snapshot
        var source = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        let selections = LockedSelectionCapabilities()
        source.installRenditionSelectionEventHandler {
            selections.append($0)
        }

        let audioA = try XCTUnwrap(snapshot.media[2])
        let declarationA = try XCTUnwrap(snapshot.participantVector.first {
            $0.participantID == 2
        }?.declaration)
        let playlistA = try declarationA.playlistURI(participantID: 2)
        let itemURL = try XCTUnwrap(URL(string: fixture.server.masterPath,
                                        relativeTo: fixture.server.baseURL)?.absoluteURL)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
                                      target: fixture.server.masterPath).status, 200)
        try serveParticipant(1, snapshot: snapshot, server: fixture.server)
        XCTAssertEqual(try rawRequest(port: fixture.server.port, target: playlistA).status, 200)
        XCTAssertTrue(selections.values.isEmpty,
                      "playlist send terminal 不能签 selection capability 或发布 selection 事件")
        for key in audioA.initializationResources {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: try fixture.server.path(for: key)).status, 200)
        }
        let firstA = try XCTUnwrap(audioA.resources.first)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: try fixture.server.path(for: firstA)).status, 200)
        XCTAssertTrue(waitUntil {
            fixture.server.completedEvidence(for: firstA)?.isComplete == true
        }, "客户端收到 body 后仍须等待 server send-terminal ledger 入账")
        let pendingItem = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: lifecycle,
            itemGeneration: 19)
        XCTAssertNil(fixture.server.currentAudioSelectionCapability(
            itemGeneration: 19, publicationSequence: snapshot.publicationSequence))
        XCTAssertNil(source.preparationPublicationBasis(
            itemURL: itemURL, item: pendingItem,
            publicationSequence: snapshot.publicationSequence),
            "真实 media 尚未覆盖三秒时 preparation basis 不得冻结 nil selection")
        for key in audioA.resources.dropFirst() {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: try fixture.server.path(for: key)).status, 200)
        }
        XCTAssertTrue(waitUntil {
            guard selections.values.count == 1,
                  let delivered = selections.values.first,
                  delivered.renditionIdentity == .init(rawValue: 2),
                  let current = fixture.server.currentAudioSelectionCapability(
                    itemGeneration: 19,
                    publicationSequence: snapshot.publicationSequence
                  ) else { return false }
            return delivered === current
        },
                      "只有 A 的 audio media full-body terminal 才能发布 selection 事实")

        let publication = try consumePublication(
            server: fixture.server, itemURL: itemURL, snapshot: snapshot)
        let selected = try XCTUnwrap(publication.participants.first {
            $0.renditionIdentity == .init(rawValue: 2)
        })
        let selectionCapability = try XCTUnwrap(publication.audioSelectionCapability)
        let completedMedia = try XCTUnwrap(selected.completedMedia.first {
            $0.backingIdentity == selectionCapability.backingIdentity
        })
        let map = try XCTUnwrap(
            fixture.publication.store.decodeCoverageMap(for: completedMedia.key))
        let requested = selectionCapability.overlap
        XCTAssertEqual(completedMedia.backingIdentity, map.resourceIdentity)
        XCTAssertEqual(selected.mediaPlaylistSnapshotIdentity, audioA.identity)
        XCTAssertEqual(selected.mediaPlaylistVersion, audioA.version)
        let timeline: PlayerItemTimelineMappingAuthority
        switch try fixture.server.makePlayerItemTimelineMappingAuthority(
            endpointAuthority: fixture.publication.audioEndpointAuthority,
            completedPublication: publication,
            itemURL: itemURL,
            item: pendingItem,
            publicationSequence: snapshot.publicationSequence,
            expectedSelection: selectionCapability) {
        case .ready(let value):
            timeline = value
        case .waitingForSelection, .invalid:
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        let context = Self.makeCoverageContext(rendition: 2, nonce: 41_001,
            timeline: timeline, selectionCapability: selectionCapability)
        XCTAssertNotNil(try fixture.server.verifiedCoverage(
            using: publication, context: context, requested: requested))

        let audioB = try XCTUnwrap(snapshot.media[4])
        let declarationB = try XCTUnwrap(snapshot.participantVector.first {
            $0.participantID == 4
        }?.declaration)
        let playlistB = try declarationB.playlistURI(participantID: 4)
        let itemURLB = itemURL
        XCTAssertEqual(try rawRequest(port: fixture.server.port, target: playlistB).status, 200)
        XCTAssertEqual(selections.values.count, 1,
                       "B playlist terminal 只能证明 playlist，不能抢占 A selection")
        source.retirePreparation()
        source = try .make(server: fixture.server)
        XCTAssertTrue(source.preparationOwner.isHistoryActive)
        source.installRenditionSelectionEventHandler { selections.append($0) }
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: fixture.server.masterPath).status, 200)
        try serveParticipant(1, snapshot: snapshot, server: fixture.server)
        XCTAssertEqual(try rawRequest(port: fixture.server.port, target: playlistB).status, 200)
        for key in audioB.initializationResources + audioB.resources {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: try fixture.server.path(for: key)).status, 200)
        }
        XCTAssertTrue(waitUntil {
            guard selections.values.count == 2,
                  let delivered = selections.values.last,
                  delivered.renditionIdentity == .init(rawValue: 4),
                  let current = fixture.server.currentAudioSelectionCapability(
                    itemGeneration: 19,
                    publicationSequence: snapshot.publicationSequence
                  ) else { return false }
            return delivered === current
        },
                      "B audio media full-body terminal 必须签发新的身份化 selection")
        XCTAssertNil(try fixture.server.verifiedCoverage(
            using: publication, context: context, requested: requested),
            "PreparedPlayhead 必须复验同一 response lease/backing/publication/rendition/"
                + "overlap/nonce/digest/range capability；B terminal 后 A capability 不得继续使用")

        let currentPublication = try consumePublication(
            server: fixture.server, itemURL: itemURLB, snapshot: snapshot)
        let currentSelection = try XCTUnwrap(currentPublication.audioSelectionCapability)
        XCTAssertEqual(currentSelection.renditionIdentity, .init(rawValue: 4))
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: lifecycle,
            itemGeneration: 19)
        func assertInvalid(_ expected: LoopbackAudioMediaSelectionCapability?,
                           _ label: String) throws {
            switch try fixture.server.makePlayerItemTimelineMappingAuthority(
                endpointAuthority: nil,
                completedPublication: currentPublication,
                itemURL: itemURLB,
                item: item,
                publicationSequence: snapshot.publicationSequence,
                expectedSelection: expected) {
            case .invalid:
                break
            case .waitingForSelection, .ready:
                XCTFail("\(label) 必须立即 invalid，不能等待或签发 mapping")
            }
        }
        try assertInvalid(nil, "server 已存在 selection 时 nil 不能作为通配符")
        try assertInvalid(selectionCapability, "同 server 已被 B 替代的 A capability 已 stale")

        source.retirePreparation()
    }

    func testFinalAudioSelectionRejectsCrossServerCapability() async throws {
        let foreignFixture = try await Task20HTTPFixture.start()
        try foreignFixture.beginPreparationHistory()
        defer { foreignFixture.shutdown() }
        let foreignSnapshot = try XCTUnwrap(foreignFixture.task19.publisher.visible)
        try serveParticipant(2, snapshot: foreignSnapshot, fixture: foreignFixture)
        let foreignSelection = try XCTUnwrap(foreignFixture.server.currentAudioSelectionCapability(
            itemGeneration: 19, publicationSequence: foreignSnapshot.publicationSequence))
        foreignFixture.retirePreparationHistory()

        let lifecycle = Task19.binding().outputLifecycleEpoch
        let fixture = try await FinalReplacementHTTPFixture.start(
            outputLifecycleEpoch: lifecycle, itemGeneration: 19)
        defer { fixture.shutdown() }
        try await fixture.serveInitialSelection()
        let snapshot = try XCTUnwrap(fixture.publication.publisher.visible)
        let publication = try consumePublication(
            server: fixture.server, itemURL: fixture.itemURL, snapshot: snapshot)
        let selection = try XCTUnwrap(publication.audioSelectionCapability)
        XCTAssertFalse(selection === foreignSelection)
        switch try fixture.server.makePlayerItemTimelineMappingAuthority(
            endpointAuthority: fixture.publication.endpointAuthority,
            completedPublication: publication, itemURL: fixture.itemURL,
            item: .init(outputLifecycleEpoch: lifecycle, itemGeneration: 19),
            publicationSequence: snapshot.publicationSequence,
            expectedSelection: foreignSelection) {
        case .invalid: break
        case .waitingForSelection, .ready:
            XCTFail("另一 server/session 的真实 capability 不得进入当前 mapping")
        }
    }

    func testStartupSelectionRequiresExactOwnerFourSecondCompletedWindow() async throws {
        let fixture = try await FinalReview2InitialHTTPFixture.start(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 42_105))
        let source = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        defer { source.retirePreparation(); fixture.shutdown() }
        let four = ExactMediaTime(value: 4, timescale: 1)
        let three = ExactMediaTime(value: 3, timescale: 1)
        try source.configureStartupSelection(duration: four)
        XCTAssertNoThrow(try source.configureStartupSelection(duration: four))
        XCTAssertThrowsError(try source.configureStartupSelection(duration: three),
                             "An owner's explicit contract cannot change even before its first GET")
        let dormant = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        XCTAssertThrowsError(try dormant.configureStartupSelection(duration: four))
        let snapshot = fixture.snapshot
        let audio = try XCTUnwrap(snapshot.media[2])
        let declaration = try XCTUnwrap(snapshot.participantVector.first { $0.participantID == 2 }?.declaration)
        let mapping = try XCTUnwrap(snapshot.aacTimelineMappings[2])
        let offset = try mapping.writtenEffectiveBase.subtracting(mapping.writtenPhysicalBase)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: declaration.playlistURI(participantID: 2)).status, 200)
        for key in audio.initializationResources {
            XCTAssertEqual(try rawRequest(port: fixture.server.port, target: fixture.server.path(for: key)).status, 200)
        }
        var start: ExactMediaTime?
        var previousEnd: ExactMediaTime?
        var observedThreeButNotFour = false
        var selected: LoopbackAudioMediaSelectionCapability?
        for (index, key) in audio.resources.enumerated() {
            let map = try XCTUnwrap(fixture.publication.store.decodeCoverageMap(for: key))
            let first = try XCTUnwrap(map.samples.first).presentationRange.start
            let last = try XCTUnwrap(map.samples.last).presentationRange.end
            let effectiveStart = try first.adding(offset)
            let effectiveEnd = try last.adding(offset)
            if let previousEnd { XCTAssertEqual(effectiveStart, previousEnd) }
            if start == nil { start = effectiveStart }
            previousEnd = effectiveEnd
            let duration = try effectiveEnd.subtracting(XCTUnwrap(start))
            XCTAssertEqual(try rawRequest(port: fixture.server.port, target: fixture.server.path(for: key)).status, 200)
            XCTAssertTrue(waitUntil { fixture.server.usage.activeResponses == 0 })
            print("AUDIO_SELECTION_RANGE publication=\(snapshot.publicationSequence) key=\(key.logicalSequence) "
                + "effective=\(effectiveStart)..\(effectiveEnd) horizon=\(String(describing: audio.effectivePlaybackHorizon))")
            selected = fixture.server.currentAudioSelectionCapability(itemGeneration: 19,
                publicationSequence: snapshot.publicationSequence)
            if index == 1 {
                XCTAssertLessThan(CMTimeCompare(duration.cmTime, three.cmTime), 0,
                                  "Two real AAC segments must reproduce the insufficient three-second prefix")
            }
            if CMTimeCompare(duration.cmTime, four.cmTime) < 0 {
                XCTAssertNil(selected, "Native readiness or three seconds cannot satisfy this owner's four-second contract")
                if CMTimeCompare(duration.cmTime, three.cmTime) >= 0 { observedThreeButNotFour = true }
            } else { break }
        }
        XCTAssertTrue(observedThreeButNotFour)
        let capability = try XCTUnwrap(selected)
        XCTAssertEqual(capability.selectionWindow.duration, four)
        XCTAssertEqual(capability.publicationSequence, snapshot.publicationSequence)
        XCTAssertLessThanOrEqual(CMTimeCompare(capability.selectionWindow.end.cmTime,
            try XCTUnwrap(audio.effectivePlaybackHorizon).cmTime), 0)
        let pointer = UnsafeRawPointer(Unmanaged.passUnretained(capability).toOpaque())
        XCTAssertLessThanOrEqual(malloc_size(pointer), 1_024,
                                "The exact duration stays inside the unchanged per-selection reservation")
        XCTAssertThrowsError(try source.configureStartupSelection(duration: three))
        source.retirePreparation()
        XCTAssertThrowsError(try source.configureStartupSelection(duration: four))
    }

    func testStartupSelectionContractDoesNotLeakToSuccessorOwner() async throws {
        let fixture = try await FinalReview2InitialHTTPFixture.start(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 42_106))
        defer { fixture.shutdown() }
        let first = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        try first.configureStartupSelection(duration: .init(value: 4, timescale: 1))
        first.retirePreparation()
        let successor = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        defer { successor.retirePreparation() }
        XCTAssertTrue(successor.preparationOwner.isHistoryActive)
        XCTAssertNoThrow(try successor.configureStartupSelection(duration: .init(value: 3, timescale: 1)))
        XCTAssertThrowsError(try first.configureStartupSelection(duration: .init(value: 3, timescale: 1)))
        XCTAssertThrowsError(try successor.configureStartupSelection(duration: .init(value: 2, timescale: 1)),
                             "No setting may weaken the completed selection floor")
    }

    func testAudioSelectionUsesFirstCompletedThreeSecondWindowInsteadOfPlaylistLiveEdge()
        async throws {
        let lifecycle = AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 42_101)
        let fixture = try await FinalReview2InitialHTTPFixture.start(
            outputLifecycleEpoch: lifecycle)
        defer { fixture.shutdown() }
        let snapshot = fixture.snapshot
        let source = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        let audio = try XCTUnwrap(snapshot.media[2])
        let declaration = try XCTUnwrap(snapshot.participantVector.first {
            $0.participantID == 2
        }?.declaration)

        XCTAssertEqual(try rawRequest(port: fixture.server.port,
                                      target: fixture.server.masterPath).status, 200)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: try declaration.playlistURI(participantID: 2)).status, 200)
        for key in audio.initializationResources {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: try fixture.server.path(for: key)).status, 200)
        }

        let firstKey = try XCTUnwrap(audio.resources.first)
        let firstMap = try XCTUnwrap(fixture.publication.store.decodeCoverageMap(for: firstKey))
        let prefixStart = try XCTUnwrap(firstMap.samples.first).presentationRange.start
        let liveEnd = try XCTUnwrap(
            fixture.publication.store.decodeCoverageMap(
                for: XCTUnwrap(audio.resources.last)
            )?.samples.last
        ).presentationRange.end
        let liveWindowStart = try liveEnd.subtracting(.init(value: 3, timescale: 1))
        for key in audio.resources.reversed() {
            let map = try XCTUnwrap(fixture.publication.store.decodeCoverageMap(for: key))
            let bytes = try fixture.resourceBytes(key)
            let ranges = Self.partition(0..<bytes.count, count: 2)
            for range in ranges {
                XCTAssertEqual(try rawRequest(port: fixture.server.port,
                    target: try fixture.server.path(for: key), headers: [
                        "Range": "bytes=\(range.lowerBound)-\(range.upperBound - 1)"
                    ]).status, 206)
            }
            if CMTimeCompare(try XCTUnwrap(map.samples.first).presentationRange.start.cmTime,
                             liveWindowStart.cmTime) <= 0 {
                break
            }
        }
        XCTAssertNil(fixture.server.currentAudioSelectionCapability(
            itemGeneration: 19,
            publicationSequence: snapshot.publicationSequence
        ), "range union 可以形成未来完成窗口，但不能冒充一次 full-body 选择终态")

        var prefixEnd = prefixStart
        var servedCount = 0
        for key in audio.resources {
            let map = try XCTUnwrap(fixture.publication.store.decodeCoverageMap(for: key))
            let end = try XCTUnwrap(map.samples.last).presentationRange.end
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: try fixture.server.path(for: key)).status, 200)
            servedCount += 1
            prefixEnd = end
            if CMTimeCompare(
                prefixEnd.cmTime,
                try prefixStart.adding(.init(value: 3, timescale: 1)).cmTime
            ) >= 0 {
                break
            }
        }
        XCTAssertLessThan(servedCount, audio.resources.count,
                          "夹具必须保留未请求的 live-edge media，才能覆盖本竞态")
        XCTAssertLessThanOrEqual(
            CMTimeCompare(prefixEnd.cmTime,
                          liveWindowStart.cmTime),
            0,
            "已请求前缀不能与旧 live-edge 三秒窗口重叠")
        XCTAssertTrue(waitUntil {
            fixture.server.currentAudioSelectionCapability(
                itemGeneration: 19,
                publicationSequence: snapshot.publicationSequence
            ) != nil
        }, "AVPlayer 已完整请求连续三秒音频后必须形成选择，不能等待未请求的 live edge")
        let selection = try XCTUnwrap(
            fixture.server.currentAudioSelectionCapability(
                itemGeneration: 19,
                publicationSequence: snapshot.publicationSequence
            )
        )
        XCTAssertLessThanOrEqual(
            CMTimeCompare(
                selection.selectionWindow.end.cmTime,
                try XCTUnwrap(audio.effectivePlaybackHorizon).cmTime
            ),
            0,
            "AAC 选择窗口不得越过当前播放列表与视频共同冻结的有效上界"
        )
        withExtendedLifetime(source) {}
    }

    @MainActor
    func testFinalRealSocketSelectionChangeReconcilesPrepareAuthorizedAndActivatedLifecycles()
        async throws {
        // 只预热深拷贝 bytes/immutable format/timing；replacement 的 graph、writer、
        // endpoint authority、publisher 与 server 仍由每个真实 invocation JIT 创建。
        try await Task21RealAACSeed.warmEncodingTemplate()
        for stage in FinalSelectionLifecycleStage.allCases {
            let harness = try await Review2LoopbackCoordinatorHarness.makeFinal(
                enablesReplacement: true)
            defer { harness.shutdownReplacement() }
            let server = try XCTUnwrap(harness.finalServer)
            let snapshot = try XCTUnwrap(harness.finalSnapshot)
            XCTAssertEqual(try rawRequest(port: server.port,
                target: server.masterPath).status, 200)
            try serveParticipant(1, snapshot: snapshot, server: server)
            try serveParticipant(2, snapshot: snapshot, server: server)
            let masterURL = try XCTUnwrap(URL(string: server.masterPath,
                relativeTo: server.baseURL)?.absoluteURL)
            XCTAssertTrue(waitForCompletedPublication(
                server: server, itemURL: masterURL,
                itemGeneration: 19, publicationSequence: snapshot.publicationSequence,
                selectedRendition: .init(rawValue: 2)))
            // `phase` 是 coordinator 正式的同步可观察边界：读取时会先排空
            // server relay 的 pending selection。这里在 B terminal 前把真实 A
            // capability 冻结为 baseline；不调用私有 consumer，也不靠 sleep。
            XCTAssertEqual(harness.coordinator.phase, .installed)
            var activation: Task<Void, Never>?
            switch stage {
            case .beforePrepare:
                break
            case .authorized:
                try await harness.prepareOnly()
                activation = await harness.startHeldActivation()
                XCTAssertEqual(harness.coordinator.phase, .authorized)
            case .activated:
                try await harness.prepareAndActivate()
                XCTAssertEqual(harness.coordinator.phase, .playing)
            }

            try serveParticipant(4, snapshot: snapshot, server: server)
            XCTAssertTrue(waitUntil {
                server.currentAudioSelectionCapability(
                    itemGeneration: 19,
                    publicationSequence: snapshot.publicationSequence)?
                    .renditionIdentity == .init(rawValue: 4)
            }, "真实 B response terminal 必须先进入 server selection authority")
            let coordinatorConsumedReplacement = await waitUntilOnMainActor {
                harness.coordinator.stopTaskCount == 1
            }
            XCTAssertTrue(coordinatorConsumedReplacement,
                          "\(stage)：B selection relay 必须先使 coordinator 消费正式 replacement authority")
            let registryRegisteredSuspend = await waitUntilOnMainActor {
                harness.hasRegisteredSuspend
            }
            XCTAssertTrue(registryRegisteredSuspend,
                          "\(stage)：coordinator 消费后 Registry 必须登记同一单飞 suspend")
            harness.releaseHeldActivation()
            await activation?.value
            let expectedPhase: AVPlayerItemCoordinatorPhase = stage == .beforePrepare
                ? .prepared : .authorized
            let replacementPrepared = await waitUntilOnMainActor(timeout: .seconds(8)) {
                harness.backendRetireCount == 1
                    && harness.currentItemGeneration == 20
                    && harness.coordinator.phase == expectedPhase
            }
            XCTAssertTrue(replacementPrepared,
                          "\(stage)：同一 stop/retire 单飞完成后必须自动绑定新 publication/item generation 并 reprepare；"
                          + "retire=\(harness.backendRetireCount)，generation=\(String(describing: harness.currentItemGeneration))，"
                          + "phase=\(harness.coordinator.phase)，error=\(harness.backendErrorDescription)")
            if stage != .beforePrepare {
                XCTAssertEqual(harness.driver.playCallCount, 2,
                    "原播放意图持有 activation 时，replacement prepare 后必须由 Registry 重新签发正速授权")
                harness.driver.emitPlaying()
                XCTAssertEqual(harness.coordinator.phase, .playing)
            }
            let retiredGraph = try XCTUnwrap(harness.retiredGraphReservation)
            XCTAssertGreaterThan(retiredGraph.applicationChargeableBytes, 0,
                "\(stage)：quiescent replacement fence 仍由 coordinator 持有，retained graph 不得报零")
            XCTAssertEqual(retiredGraph.coordinatorReservationCount, 0,
                "\(stage)：replacement retirement 后资源根不得重复计入HLS state")
            let reserved = AVPlayerItemCoordinator.retainedGraphFutureReservationSnapshot
            XCTAssertEqual(retiredGraph.applicationChargeableBytes,
                           reserved.installedMaximumBranchBytes,
                "\(stage)：quiescent tail 必须保留原 stop 与互斥终态最大分支的完整预留")
            XCTAssertLessThanOrEqual(retiredGraph.applicationChargeableBytes,
                                    AVPlayerRetainedGraphCapacityLedger.maximumBytes)
            XCTAssertEqual(retiredGraph.allocationIdentityCount, 2,
                "\(stage)：两个原 allocation 是 stop 与 max(capability, receipt+fence)")
        }
    }

    @MainActor
    func testFinalAdvertisedAlternativeAccessLogRunsExactlyOneRegistryReplacement()
        async throws {
        let harness = try await Review2LoopbackCoordinatorHarness.makeFinal(enablesReplacement: true)
        defer { harness.driver.releasePauseCompletion(); harness.shutdownReplacement() }
        let server = try XCTUnwrap(harness.finalServer)
        let snapshot = try XCTUnwrap(harness.finalSnapshot)
        XCTAssertEqual(try rawRequest(port: server.port, target: server.masterPath).status, 200)
        try serveParticipant(1, snapshot: snapshot, server: server)
        try serveParticipant(2, snapshot: snapshot, server: server)
        try await harness.prepareAndActivate()
        XCTAssertEqual(harness.coordinator.phase, .playing)
        XCTAssertEqual(harness.coordinator.selectedRenditions, [.init(rawValue: 2)])
        let item = try XCTUnwrap(harness.currentItemIdentity)
        let aKey = try XCTUnwrap(snapshot.media[2]?.resources.first)
        let bKey = try XCTUnwrap(snapshot.media[4]?.resources.first)
        let aURL = try XCTUnwrap(URL(string: server.path(for: aKey),
            relativeTo: server.baseURL)?.absoluteURL)
        let bURL = try XCTUnwrap(URL(string: server.path(for: bKey),
            relativeTo: server.baseURL)?.absoluteURL)
        let acceptedMediaBeforeLog = server.acceptedGETSnapshot().mediaCount
        XCTAssertFalse(server.completedEvidence(for: bKey)?.isComplete ?? false)

        harness.coordinator.observeAccessLogURI(aURL, item: item)
        XCTAssertEqual(harness.coordinator.phase, .playing)
        XCTAssertEqual(harness.coordinator.invalidationCount, 0)
        XCTAssertEqual(harness.coordinator.stopTaskCount, 0)
        XCTAssertFalse(harness.hasRegisteredSuspend)
        XCTAssertEqual(harness.driver.playCallCount, 1)

        harness.driver.holdPauseCompletion = true
        harness.coordinator.observeAccessLogURI(bURL, item: item)
        for _ in 0..<8 {
            harness.coordinator.observeAccessLogURI(bURL, item: item)
            harness.coordinator.observeAccessLogURI(aURL, item: item)
        }
        let heldAtQuiescence = await waitUntilOnMainActor {
            harness.coordinator.phase == .stopping
                && harness.hasRegisteredSuspend
                && harness.driver.hasHeldPauseCompletion
        }
        XCTAssertTrue(heldAtQuiescence,
                      "真实已广告 B URI 必须经原 coordinator/Registry 到达 direct-state quiescence")
        XCTAssertEqual(server.acceptedGETSnapshot().mediaCount, acceptedMediaBeforeLog,
                       "此 replacement 必须仅由 access log 驱动，不能偷偷请求 B body")
        XCTAssertFalse(server.completedEvidence(for: bKey)?.isComplete ?? false)
        XCTAssertEqual(harness.coordinator.invalidationCount, 1)
        XCTAssertEqual(harness.coordinator.stopTaskCount, 1)
        XCTAssertEqual(harness.backendRetireCount, 0)
        XCTAssertEqual(harness.backendReprepareCount, 0)
        XCTAssertEqual(harness.driver.rate, 0)
        XCTAssertEqual(harness.driver.playCallCount, 1,
                       "quiescence 未证实时不能重新产生正 rate")

        harness.driver.releasePauseCompletion()
        let reprepared = await waitUntilOnMainActor(timeout: .seconds(8)) {
            harness.currentItemGeneration == 20
                && harness.coordinator.phase == .authorized
                && harness.driver.playCallCount == 2
        }
        XCTAssertTrue(reprepared, harness.backendErrorDescription)
        XCTAssertEqual(harness.coordinator.invalidationCount, 1)
        XCTAssertEqual(harness.coordinator.stopTaskCount, 1)
        XCTAssertEqual(harness.backendRetireCount, 1)
        XCTAssertEqual(harness.backendReprepareCount, 1)
        XCTAssertEqual(harness.driver.playCallCount, 2,
                       "后继只能消费 Registry 为新 generation 签发的一次正速授权")
    }

    @MainActor
    func testFinalAccessLogUsesServerBoundRouteAuthorityAndRejectsUnknownMalformedLocalPaths()
        async throws {
        for malformedCase in 0..<3 {
            let harness = try await Review2LoopbackCoordinatorHarness.makeFinal()
            defer { harness.shutdownReplacement() }
            let server = try XCTUnwrap(harness.finalServer)
            let snapshot = try XCTUnwrap(harness.finalSnapshot)
            XCTAssertEqual(try rawRequest(port: server.port,
                target: server.masterPath).status, 200)
            try serveParticipant(1, snapshot: snapshot, server: server)
            try serveParticipant(2, snapshot: snapshot, server: server)
            try await harness.prepareAndActivate()
            XCTAssertEqual(harness.coordinator.selectedRenditions, [.init(rawValue: 2)])
            let item = try XCTUnwrap(harness.currentItemIdentity)
            let aKey = try XCTUnwrap(snapshot.media[2]?.resources.first)
            let aPath = try server.path(for: aKey)
            let aURL = try XCTUnwrap(URL(string: aPath,
                relativeTo: server.baseURL)?.absoluteURL)
            harness.coordinator.observeAccessLogURI(aURL, item: item)
            for foreign in [
                "https://127.0.0.1:\(server.port)\(aPath)",
                "http://127.0.0.1:\(server.port == 65_535 ? 1 : server.port + 1)\(aPath)",
                "http://localhost:\(server.port)\(aPath)",
                "http://127.1:\(server.port)\(aPath)",
            ] {
                harness.coordinator.observeAccessLogURI(try XCTUnwrap(URL(string: foreign)), item: item)
                XCTAssertEqual(harness.coordinator.phase, .playing,
                               "非当前 canonical scheme/host/port 不得借本地 path 失效 item")
            }
            XCTAssertFalse(harness.hasRegisteredSuspend)
            let malformed = [
                "/v1/\(server.sessionToken)/19/1/audio/unknown/0.m4s?p=999&a=unknown",
                aPath.replacingOccurrences(of: "\(aKey.logicalSequence).m4s", with: "999999.m4s"),
                "/v1/\(server.sessionToken)/19/1/audio/2/%2e%2e/0.m4s",
            ][malformedCase]
            let invalidURL = try XCTUnwrap(URL(string: malformed,
                relativeTo: server.baseURL)?.absoluteURL)
            harness.coordinator.observeAccessLogURI(invalidURL, item: item)
            XCTAssertEqual(harness.coordinator.phase, .stopping)
            XCTAssertEqual(harness.driver.rate, 0,
                           "同一 canonical authority 的未知或畸形 URI 必须同步关闭正速")
            XCTAssertEqual(harness.coordinator.invalidationCount, 1)
            XCTAssertEqual(harness.coordinator.stopTaskCount, 1)
            XCTAssertFalse(harness.hasRegisteredSuspend,
                           "transport item failure 不能冒充 rendition replacement")
            for _ in 0..<8 {
                harness.coordinator.observeAccessLogURI(invalidURL, item: item)
                harness.coordinator.observeAccessLogURI(aURL, item: item)
            }
            do {
                _ = try await harness.coordinator.prepareCurrentItem()
                XCTFail("首次当前 authority fault 必须保持为 itemFailed")
            } catch {
                XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .itemFailed)
            }
            XCTAssertEqual(harness.coordinator.invalidationCount, 1)
            XCTAssertEqual(harness.coordinator.stopTaskCount, 1)
            XCTAssertEqual(harness.backendReprepareCount, 0)
        }
    }

    func testFinalPublicationMaxCASPublishesOnlyForwardProgressAndSuppressesOldHorizonCallbacks()
        async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let source = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        let events = LockedInts()
        source.installCompletedPublicationEventHandler { events.append(Int($0)) }
        let first = try XCTUnwrap(fixture.task19.publisher.visible)
        try serveFullPublication(first, fixture: fixture, includeMaster: true)
        XCTAssertTrue(waitUntil {
            events.values == [Int(first.publicationSequence)]
        }, "首个 publication 必须等真实 send terminal/max-CAS 下游完成")
        let oldMedia = try XCTUnwrap(first.media[2]?.resources.first)
        try await fixture.task19.offerBoth(count: 1)
        XCTAssertEqual(try fixture.task19.publisher.publish(
            ticket: fixture.task19.publisher.ticket, now: Task19.second), .published)
        let current = try XCTUnwrap(fixture.task19.publisher.visible)
        try serveFullPublication(current, fixture: fixture, includeMaster: true)
        XCTAssertTrue(waitUntil {
            events.values.last == Int(current.publicationSequence)
        }, "当前 publication 必须等真实 send terminal/max-CAS 下游完成")
        let countAtCurrent = events.values.count

        XCTAssertEqual(try rawRequest(port: fixture.server.port,
            target: try fixture.server.path(for: oldMedia)).status, 200,
            "availability horizon 内 N-1 backing 仍可服务")
        XCTAssertEqual(events.values.count, countAtCurrent,
                       "N 已发布后，N-1 horizon terminal 必须在 max-CAS 下游前被抑制")
        XCTAssertEqual(events.values, Array(Set(events.values)).sorted(),
                       "下游只能观察真正前进且每个 sequence 一次的 publication 值")
        let latest = source.consumeLatestCompletedPublication(itemURL: try masterURL(for: fixture),
            item: .init(outputLifecycleEpoch:
                AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 41_200),
                itemGeneration: 19))
        XCTAssertEqual(latest?.publicationSequence, current.publicationSequence)
    }

    func testAACHTTPFinalizationChargeLeaseSurvivesQueuedTailAndRollsBackFailedInstall()
        throws {
        let ledger = HLSDeliveryApplicationChargeLedger.shared
        let bytes = LoopbackStorageLayout.current.aacHTTPFinalizationMetadataBytes
        let baseline = ledger.chargedBytes

        weak var failedInstallLease: AACHTTPFinalizationChargeLease?
        do {
            let owner = try AACHTTPFinalizationChargeLease(bytes: bytes)
            failedInstallLease = owner
            var observerAlias: AACHTTPFinalizationChargeLease? = owner
            XCTAssertEqual(ledger.chargedBytes, baseline + bytes)
            observerAlias = nil
            _ = observerAlias
        }
        XCTAssertNil(failedInstallLease,
                     "注册失败清除server/observer alias后必须归还固定metadata账")
        XCTAssertEqual(ledger.chargedBytes, baseline)

        var owner: AACHTTPFinalizationChargeLease? = try .init(bytes: bytes)
        weak let queuedLease = owner
        var queuedTail: (() -> Void)? = { [lease = try XCTUnwrap(owner)] in
            _ = lease
        }
        owner = nil
        XCTAssertNotNil(queuedLease,
                        "server retire放弃自身alias时，已排队尾沿必须继续持账")
        XCTAssertEqual(ledger.chargedBytes, baseline + bytes)
        queuedTail?()
        queuedTail = nil
        XCTAssertNil(queuedLease, "最后queued alias退出后才能归还delivery账")
        XCTAssertEqual(ledger.chargedBytes, baseline)
    }
}
