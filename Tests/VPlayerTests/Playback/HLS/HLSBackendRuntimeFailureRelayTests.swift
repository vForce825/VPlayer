// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AudioToolbox
import CryptoKit
import XCTest
import Network
import VPlayerCore
@testable import VPlayer
@testable import VPlayerPlayback

/// Task22-F 的 production 装配边界。整图 fixture 由 root runner 在模拟器上执行；这里先
/// 固定系统 builder 不能接受第二条 source 或脱离同一 lifecycle 的 graph authority。

final class HLSBackendRuntimeFailureRelayTests: HLSAVPlayerBackendTestCase {
    func testDormantRuntimeFirstFailureReplaysOnceOutsideRelayLock() throws {
        print("HLS 有域首错实际尺寸：eventStride=\(MemoryLayout<PlaybackPipelineEvent>.stride) " +
            "ticketStride=\(MemoryLayout<PrepareTicket>.stride) " +
            "scopeStride=\(MemoryLayout<PlaybackBackendPrepareFailureScope>.stride) " +
            "snapshotStride=\(MemoryLayout<ErrorDiagnosticSnapshot>.stride) " +
            "relayReservation=\(PlaybackRuntimeAllocationReservations.systemAndPipelineRelay.total)/4096")
        XCTAssertLessThanOrEqual(PlaybackRuntimeAllocationReservations.systemAndPipelineRelay.total,
            PlaybackRuntimeAllocationReservations.systemAndPipelineRelayHardCap,
            "新增有域首错不得扩大固定事件槽而突破既有 4 KiB 硬上限")
        let recorded = HLSRuntimeFailureTestRecorder()
        let relay = try Self.makeRuntimeFailureRelay(in: .shared) { diagnostic, _ in
            recorded.recordAndCloseRelay(diagnostic)
        }
        print("HLS 首错元数据上界：\(relay.knownAllocationUpperBoundBytes)/2048；对象 malloc 实测，capture 为固定 ABI 保守余量")
        XCTAssertLessThanOrEqual(relay.knownAllocationUpperBoundBytes,
            HLSRuntimeFailureMetadataOwner.reservationBytes)
        recorded.installRelayForReentrantClose(relay)
        let first = ErrorDiagnosticSnapshot(NSError(domain: "HLS.Prefix.NextOffer", code: -61))
        relay.record(first)
        relay.record(ErrorDiagnosticSnapshot(NSError(domain: "HLS.Secondary", code: -62)))
        XCTAssertTrue(recorded.diagnostics.isEmpty, "prepare 完成前仅保留一个首错槽")
        relay.arm()
        XCTAssertEqual(recorded.diagnostics, [first],
            "arm 须回放 prefix 成功至 SDK prepare 完成之间已到达的首错")
        relay.arm()
        relay.record(ErrorDiagnosticSnapshot(NSError(domain: "HLS.AfterClose", code: -63)))
        XCTAssertEqual(recorded.diagnostics, [first],
            "sink 回入 close 不得锁死，重复 arm 或后继错误不得再投递")
    }

    func testRuntimeFailureMetadataChargeSurvivesCloseAndQueuedSnapshotUntilLastAlias() async throws {
        let harness = BackendOwnershipTestHarness()
        await harness.playLocal()
        do {
            let ticket = try XCTUnwrap(harness.registry.outputResourceContextSnapshot()?.prepareTicket)
            let application = HLSDeliveryApplicationChargeLedger()
            var context: PlaybackResourceContextLedger? = PlaybackResourceContextLedger(applicationLedger: application)
            weak let weakContext = context
            let queued = HLSRuntimeFailureQueuedEventRecorder()
            var relay: HLSRuntimeFailureRelay? = try Self.makeRuntimeFailureRelay(in: try XCTUnwrap(context)) {
                diagnostic, owner in
                queued.record(.backendFailed(diagnostic, prepareScope: .init(ticket: ticket),
                    metadataOwner: owner))
            }
            weak let weakRelay = relay
            XCTAssertEqual(context?.chargedBytes, HLSRuntimeFailureMetadataOwner.reservationBytes)
            XCTAssertEqual(application.chargedBytes, HLSRuntimeFailureMetadataOwner.reservationBytes)
            relay?.arm()
            relay?.record(ErrorDiagnosticSnapshot(NSError(domain: "HLS.QueuedFirst", code: -91)))
            XCTAssertTrue(queued.hasEvent, "真实首错 sink 必须把同一 snapshot 与费用 owner 放入事件")
            relay?.close()
            XCTAssertEqual(context?.chargedBytes, HLSRuntimeFailureMetadataOwner.reservationBytes,
                "close 不能归还仍被 relay 与排队事件使用的费用")
            relay = nil
            XCTAssertNil(weakRelay)
            XCTAssertEqual(context?.chargedBytes, HLSRuntimeFailureMetadataOwner.reservationBytes,
                "排队事件是最后 alias，relay 析构仍不得退费")
            context = nil
            XCTAssertNotNil(weakContext, "owner 须强持既有 ledger，不能靠 reservation 的 weak ledger")
            XCTAssertEqual(application.chargedBytes, HLSRuntimeFailureMetadataOwner.reservationBytes)
            queued.clear()
            XCTAssertNil(weakContext, "最后 queued snapshot alias 消失后释放同一 ledger")
            XCTAssertEqual(application.chargedBytes, 0, "两级 reservation 最终仅归还一次")
        } catch {
            await harness.controller.stop()
            await harness.registry.joinOwnedTerminalCleanup()
            throw error
        }
        await harness.controller.stop()
        await harness.registry.joinOwnedTerminalCleanup()
    }

    func testRuntimeFailureGraphFactoryThrowReleasesEarlyMetadataCharge() async throws {
        let harness = BackendOwnershipTestHarness()
        await harness.playLocal()
        do {
            let backend = try XCTUnwrap(harness.factory.createdBackends.first)
            let invocation = try XCTUnwrap(backend.prepareInvocationForTesting,
                "必须使用真实 Registry 调用 backend 时的 invocation，不能自行制造权限")
            let application = HLSDeliveryApplicationChargeLedger()
            let context = PlaybackResourceContextLedger(applicationLedger: application)
            let reachedFactory = HLSRuntimeFailureFactoryProbe()
            let expected = ErrorDiagnosticSnapshot(NSError(domain: "HLS.Factory.BeforePrefix", code: -92))
            let builder = try SystemHLSOutputItemBundleBuilder(
                sourceURL: URL(string: "http://localhost/fixture.ts")!, applicationLedger: application,
                resourceContextLedger: context, graphFactory: { _, _, actualApplication, _ in
                    reachedFactory.mark()
                    XCTAssertTrue(actualApplication === application)
                    XCTAssertEqual(context.chargedBytes, HLSRuntimeFailureMetadataOwner.reservationBytes,
                        "graph factory 首次调用前已预费，不依赖 playable prefix 后的 owner")
                    XCTAssertEqual(application.chargedBytes, HLSRuntimeFailureMetadataOwner.reservationBytes)
                    throw expected
                })
            do {
                _ = try await builder.makeBundle(invocation: invocation)
                XCTFail("真实 factory throw 不应制造 bundle")
            } catch {
                XCTAssertEqual(PlaybackErrorDiagnostics.snapshot(error), expected)
            }
            XCTAssertTrue(reachedFactory.wasReached)
            XCTAssertEqual(context.chargedBytes, 0)
            XCTAssertEqual(application.chargedBytes, 0,
                "早期 throw 必须释放 owner/两级 token，不需要虚构 producer receipt")
            let otherApplication = HLSDeliveryApplicationChargeLedger()
            XCTAssertThrowsError(try SystemHLSOutputItemBundleBuilder(
                sourceURL: URL(string: "http://localhost/fixture.ts")!, applicationLedger: otherApplication,
                resourceContextLedger: context, graphFactory: { _, _, _, _ in throw expected }),
                "显式 local fixture 必须核对同一全局账，不能出现配对错账假结论")
            XCTAssertEqual(otherApplication.chargedBytes, 0)
        } catch {
            await harness.controller.stop()
            await harness.registry.joinOwnedTerminalCleanup()
            throw error
        }
        await harness.controller.stop()
        await harness.registry.joinOwnedTerminalCleanup()
    }

    func testRetiredPrepareAttemptCannotFailNextAttemptWithRealPlayablePrefix() async throws {
        let recorded = HLSRuntimeFailureTestRecorder()
        let sharedSink: @Sendable (ErrorDiagnosticSnapshot, HLSRuntimeFailureMetadataOwner) -> Void = { diagnostic, _ in recorded.record(diagnostic) }
        // 两个 attempt 共用同一上游 sink，不能依靠 PrepareTicket 区分内部重试。
        let oldRelay = try Self.makeRuntimeFailureRelay(in: .shared, sink: sharedSink)
        let oldError = ErrorDiagnosticSnapshot(NSError(domain: "HLS.FirstAttempt", code: -64))
        oldRelay.record(oldError)
        let first = HLSOutputItemBundle(
            startProducer: { throw oldError }, retireProducer: { true }, runtimeFailure: oldRelay)
        do {
            try await first.prepareProducer()
            XCTFail("首个 attempt 必须失败")
        } catch {
            XCTAssertEqual(PlaybackErrorDiagnostics.snapshot(error), oldError)
        }
        XCTAssertEqual(first.currentLifecycle, .retired)
        XCTAssertTrue(HLSPrepareRetryPolicy.shouldRetry(completedAttemptCount: 1,
            maximumAttemptCount: 2, producerRetirementConfirmed: true,
            playerInstallationAttempted: false))

        let file = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "task22-progressive-h264-aac-16s.ts", withExtension: nil))
        let server = try Task22LatePublicationFixtureServer(fileURL: file)
        let authority = try SystemHLSMediaGraphAuthority(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 22_102),
            publicationDeadlineNanoseconds: 10_000_000_000)
        let assembler = HLSMediaGraphAssembler(sourceURL: server.sourceURL,
            applicationLedger: HLSDeliveryApplicationChargeLedger(),
            demuxer: FFmpegDemuxer(timeoutUS: 120_000_000),
            graph: SystemHLSDeliveryGraph(authority: authority))
        let currentRelay = try Self.makeRuntimeFailureRelay(in: .shared, sink: sharedSink)
        let second = HLSOutputItemBundle(
            startProducer: { try await assembler.startUntilPlayablePrefix() },
            retireProducer: { await assembler.retireAndAwaitReceipt() },
            runtimeFailure: currentRelay)
        do {
            try await second.prepareProducer()
            XCTAssertNotNil(authority.publicationForTesting.publisher?.visible,
                "第二个 attempt 必须凭真实 callback 取得可播前缀")
            second.armRuntimeFailure()
            first.armRuntimeFailure()
            oldRelay.record(ErrorDiagnosticSnapshot(NSError(domain: "HLS.LateOldCallback", code: -65)))
            XCTAssertTrue(recorded.diagnostics.isEmpty,
                "退休的首个 attempt 即使迟到或误 arm，也不得把共用 sink 的成功后继杀死")
            let currentError = ErrorDiagnosticSnapshot(NSError(domain: "HLS.CurrentAttempt", code: -66))
            currentRelay.record(currentError)
            XCTAssertEqual(recorded.diagnostics, [currentError])
        } catch {
            XCTFail("第二个真实前缀 attempt 未成功：\(error)")
        }
        server.stop()
        let retired = await second.retireProducerGraph()
        XCTAssertTrue(retired)
    }

    func testLateRealPublicationOfferFailureReachesAuthorityBeforeSourceEOF()
        async throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "task22-progressive-h264-aac-16s.ts", withExtension: nil))
        let server = try Task22LatePublicationFixtureServer(fileURL: file)
        let lifecycle = AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 22_101)
        let failureArrived = HLSBackendAsyncSignal()
        let authority = try SystemHLSMediaGraphAuthority(lifecycle: lifecycle,
            publicationDeadlineNanoseconds: 10_000_000_000,
            failureSink: { _ in failureArrived.signal() })
        let publication = authority.publicationForTesting
        let gate = Task22LatePublicationReceiveGate()
        publication.installBeforeReceiveForTesting { object in gate.receive(object) }
        let assembler = HLSMediaGraphAssembler(
            sourceURL: server.sourceURL,
            applicationLedger: HLSDeliveryApplicationChargeLedger(),
            demuxer: FFmpegDemuxer(timeoutUS: 120_000_000),
            graph: SystemHLSDeliveryGraph(authority: authority))

        do {
            _ = try await assembler.startUntilPlayablePrefix()
            XCTAssertNotNil(publication.publisher?.visible, "必须先完成真实前缀发布")
            XCTAssertNil(authority.failureDiagnostic)
            let blocked = await Task.detached { gate.waitUntilBlocked() }.value
            XCTAssertTrue(blocked, "必须先挡住已经 sealed 的真实后继 media callback")
            XCTAssertFalse(server.hasSentSourceEOF, "错误发生前 source 不能到达 EOF")

            // 关闭同一个真实 publisher；下一真实 object 必须继续走 validate/offer。
            let publisher = try XCTUnwrap(publication.publisher)
            publisher.close()
            gate.release()

            var publicationFailure: ErrorDiagnosticSnapshot?
            let offerDeadline = ContinuousClock.now + .seconds(2)
            while publicationFailure == nil, ContinuousClock.now < offerDeadline {
                do { _ = try publication.waitForVisible(until: Date()) }
                catch { publicationFailure = PlaybackErrorDiagnostics.snapshot(error) }
                if publicationFailure == nil { try await Task.sleep(for: .milliseconds(5)) }
            }
            let first = try XCTUnwrap(publicationFailure,
                "必须命中 receive catch；不能用 worker/EOF 异常代替真实 offer 异常")
            XCTAssertTrue(first.summary.contains("closed"), first.summary)

            if authority.failureDiagnostic == nil {
                _ = await failureArrived.wait(timeout: .milliseconds(250))
            }
            XCTAssertFalse(server.hasSentSourceEOF)
            XCTAssertFalse(gate.didTimeout, "测试 gate 必须由测试显式放行")
            XCTAssertEqual(authority.failureDiagnostic, first,
                "起播后的 publication 首错必须立即上行；不能等待 source EOF 才发现")
        } catch {
            XCTFail("真实 late offer 回归未走到目标断言：\(error)")
        }

        gate.release()
        server.stop()
        let retired = await assembler.retireAndAwaitReceipt()
        XCTAssertTrue(retired, "测试必须退休真实 writer/server 图")
    }

    func testLivePublicationCommitUsesTheLoopbackMonotonicTimeDomain() async throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "task22-progressive-h264-aac-16s.ts", withExtension: nil))
        let server = try Task22LatePublicationFixtureServer(fileURL: file)
        let authority = try SystemHLSMediaGraphAuthority(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 22_201))
        let publication = authority.publicationForTesting
        let gate = Task22LatePublicationReceiveGate()
        publication.installBeforeReceiveForTesting { object in gate.receive(object) }
        let assembler = HLSMediaGraphAssembler(sourceURL: server.sourceURL,
            applicationLedger: HLSDeliveryApplicationChargeLedger(),
            demuxer: FFmpegDemuxer(timeoutUS: 120_000_000),
            graph: SystemHLSDeliveryGraph(authority: authority))
        let before = SystemHLSLoopbackClock.nowNanoseconds()
        do {
            _ = try await assembler.startUntilPlayablePrefix()
            let after = SystemHLSLoopbackClock.nowNanoseconds()
            let committed = try XCTUnwrap(publication.publisher?.ticket.previousPublishInstant)
            XCTAssertGreaterThanOrEqual(committed, before,
                "Production publication must use the same monotonic domain as HTTP residency, not segment ordinals")
            XCTAssertLessThanOrEqual(committed, after)
            XCTAssertFalse(server.hasSentSourceEOF)
        } catch {
            XCTFail("The real writer must reach its live prefix before the clock assertion: \(error)")
        }
        gate.release()
        server.stop()
        let retired = await assembler.retireAndAwaitReceipt()
        XCTAssertTrue(retired)
    }

    func testLiveLongGOPPendingSegmentPublishesWithoutAnotherCallback() async throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "homepod-live-h264-aac-80s", withExtension: "ts", subdirectory: "Video"))
        // A bounded 60s source prefix supplies the six-segment startup plus
        // the pending segment. Holding a publication callback must not enqueue
        // the entire 80s burst behind it and exhaust the native relay.
        let server = try Task22LatePublicationFixtureServer(
            fileURL: file)
        let authority = try SystemHLSMediaGraphAuthority(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 22_202))
        let publication = authority.publicationForTesting
        let gate = Task22LatePublicationReceiveGate()
        publication.installBeforeReceiveForTesting { object in gate.receive(object) }
        // Keep the deliberately incomplete live HTTP body inside its read budget
        // for the whole publication observation; network timeout is a different test.
        let assembler = HLSMediaGraphAssembler(sourceURL: server.sourceURL,
            applicationLedger: HLSDeliveryApplicationChargeLedger(),
            demuxer: FFmpegDemuxer(timeoutUS: 120_000_000),
            graph: SystemHLSDeliveryGraph(authority: authority))
        do {
            _ = try await assembler.startUntilPlayablePrefix()
            let publisher = try XCTUnwrap(publication.publisher)
            let initial = try XCTUnwrap(publisher.visible)
            let video = try XCTUnwrap(publication.declaration?.video?.participantID)
            XCTAssertEqual(initial.media[video]?.logicalSequences.last, 5)
            gate.releaseThrough(6)
            let nextBlocked = await Task.detached { gate.waitUntilBlocked(atLeast: 7) }.value
            XCTAssertTrue(nextBlocked, "The next callback must be held outside the real publication graph")
            _ = try await waitUntilBackendCondition(timeout: .seconds(7), pollInterval: .milliseconds(10)) {
                publisher.visible?.media[video]?.logicalSequences.last != 5 || authority.failureDiagnostic != nil
            }
            XCTAssertNil(authority.failureDiagnostic)
            XCTAssertEqual(publisher.visible?.media[video]?.logicalSequences.last, 6,
                "A sealed pending 5s segment must publish when its real-time gate opens, with no callback or EOF to drive it")
            XCTAssertFalse(publisher.visible!.media.values.contains { $0.text.contains("#EXT-X-ENDLIST") })
            XCTAssertFalse(server.hasSentSourceEOF)
            XCTAssertFalse(gate.didTimeout)
        } catch {
            XCTFail("The real long-GOP writer must reach the live gate assertion: \(error)")
        }
        gate.release()
        server.stop()
        let retired = await assembler.retireAndAwaitReceipt()
        XCTAssertTrue(retired)
    }

    func testLiveLongGOPBurstContinuesBeyondSixtyFiveSecondsWithoutEOF() async throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "homepod-live-h264-aac-80s", withExtension: "ts", subdirectory: "Video"))
        let server = try Task22LatePublicationFixtureServer(
            fileURL: file, sendEntireBodyWithoutEOF: true)
        let authority = try SystemHLSMediaGraphAuthority(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 22_203))
        let publication = authority.publicationForTesting
        // Keep the deliberately incomplete live HTTP body inside its read budget
        // for the whole publication observation; network timeout is a different test.
        let assembler = HLSMediaGraphAssembler(sourceURL: server.sourceURL,
            applicationLedger: HLSDeliveryApplicationChargeLedger(),
            demuxer: FFmpegDemuxer(timeoutUS: 120_000_000),
            graph: SystemHLSDeliveryGraph(authority: authority))
        do {
            _ = try await assembler.startUntilPlayablePrefix()
            let publisher = try XCTUnwrap(publication.publisher)
            let store = try XCTUnwrap(publication.store)
            let video = try XCTUnwrap(publication.declaration?.video?.participantID)
            let (initial, initialCommit) = try store.domain.sync {
                (try XCTUnwrap(publisher.visible),
                 try XCTUnwrap(publisher.ticket.previousPublishInstant))
            }
            let initialSequence = try XCTUnwrap(initial.media[video]?.logicalSequences.last)
            XCTAssertEqual(initialSequence, 5)
            // The body arrives as a burst, but the production graph must bound its
            // producer and keep publishing on real five-second gates. No test calls
            // publisher.publish, finishes a writer, or manufactures a receipt.
            let deadline = ContinuousClock.now + .seconds(75)
            var lastCommit = initialCommit
            var lastSequence = initialSequence
            var maximumPending = 0
            while lastSequence < 13, authority.failureDiagnostic == nil,
                  ContinuousClock.now < deadline {
                // Snapshot and commit instant must describe the same transaction.
                // A delayed polling task may miss a valid five-second publication.
                let (snapshot, committed) = try store.domain.sync {
                    (try XCTUnwrap(publisher.visible),
                     try XCTUnwrap(publisher.ticket.previousPublishInstant))
                }
                let current = try XCTUnwrap(snapshot.media[video]?.logicalSequences.last)
                XCTAssertGreaterThanOrEqual(current, lastSequence)
                if current > lastSequence {
                    let elapsedGates = Int64(current - lastSequence) * 5_000_000_000
                    XCTAssertGreaterThanOrEqual(committed - lastCommit, elapsedGates,
                        "Burst input cannot bypass any production five-second monotonic gate")
                    lastCommit = committed
                }
                lastSequence = current
                maximumPending = max(maximumPending, publisher.pendingLogicalSequenceCount)
                XCTAssertFalse(snapshot.media.values.contains { $0.text.contains("#EXT-X-ENDLIST") })
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertNil(authority.failureDiagnostic,
                "Continuous long-GOP input must not fail at callback 12 with an eight-segment backlog")
            XCTAssertGreaterThanOrEqual(lastSequence, 13,
                "A live playlist must cover at least 70 seconds of real media without natural-end drain")
            XCTAssertLessThanOrEqual(maximumPending, 8,
                "Fixing the clock must preserve the bounded publication backlog")
            XCTAssertGreaterThanOrEqual(lastCommit - initialCommit, 40_000_000_000,
                "Eight live five-second commits must occur after the genuine six-segment prefix")
            let coverage = try XCTUnwrap(publisher.visible?.coverage.participants.first {
                $0.participantID == video
            })
            let horizon = try XCTUnwrap(coverage.ranges.last?.end)
            XCTAssertGreaterThanOrEqual(CMTimeGetSeconds(horizon.cmTime) - 10, 70)
            for range in coverage.ranges {
                XCTAssertEqual(CMTimeGetSeconds(range.duration.cmTime), 5, accuracy: 0.001,
                    "This fixture must exercise genuine 5s GOP segments, not one-second callbacks")
            }
            XCTAssertFalse(server.hasSentSourceEOF)
        } catch {
            XCTFail("The production continuous-live path failed before its progress assertion: \(error)")
        }
        server.stop()
        let retired = await assembler.retireAndAwaitReceipt()
        XCTAssertTrue(retired, "The continuous source must retire without relying on source EOF")
    }

    func testLiveInjectedClockRetiresTheBackpressuredProducerAndRejectsLateWake() async throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "homepod-live-h264-aac-80s", withExtension: "ts", subdirectory: "Video"))
        let server = try Task22LatePublicationFixtureServer(
            fileURL: file, sendEntireBodyWithoutEOF: true)
        let clock = ManualPlaybackClock(90_000_000_000)
        let authority = try SystemHLSMediaGraphAuthority(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 22_204),
            publicationClock: clock)
        let publication = authority.publicationForTesting
        let assembler = HLSMediaGraphAssembler(sourceURL: server.sourceURL,
            applicationLedger: HLSDeliveryApplicationChargeLedger(),
            demuxer: FFmpegDemuxer(timeoutUS: 120_000_000),
            graph: SystemHLSDeliveryGraph(authority: authority))
        var retiredPublisher: HLSPublicationCoordinator?
        var frozenSequence: UInt64?
        do {
            _ = try await assembler.startUntilPlayablePrefix()
            let publisher = try XCTUnwrap(publication.publisher)
            retiredPublisher = publisher
            XCTAssertEqual(publisher.ticket.previousPublishInstant, 90_000_000_000)
            XCTAssertEqual(publication.store?.monotonicNowNanoseconds, 90_000_000_000,
                "HTTP residency and publication must sample the same injected domain")
            _ = try await waitUntilBackendCondition(timeout: .seconds(10), pollInterval: .milliseconds(5)) {
                publisher.shouldBackpressureProducer || authority.failureDiagnostic != nil
            }
            XCTAssertTrue(publisher.shouldBackpressureProducer,
                "The real burst-fed worker must reach a bounded common-prefix wait")
            XCTAssertNil(authority.failureDiagnostic)
            XCTAssertLessThanOrEqual(publisher.pendingLogicalSequenceCount, 8)
            frozenSequence = publisher.visible?.publicationSequence
        } catch {
            XCTFail("The actual producer did not reach its capacity wait: \(error)")
        }
        // Retirement must interrupt the producer wait before joining that worker.
        let retired = await assembler.retireAndAwaitReceipt()
        server.stop()
        XCTAssertTrue(retired)
        clock.advance(nanoseconds: 150_000_000_000)
        clock.fireDeadlineTimerEarly()
        await Task.yield()
        XCTAssertEqual(retiredPublisher?.visible?.publicationSequence, frozenSequence)
        XCTAssertTrue(retiredPublisher?.isClosed == true)
        XCTAssertFalse(clock.hasScheduledDeadlineTimer)
        XCTAssertEqual(publication.store?.capacityWaiterCount, 0)
    }

    func testLiveInjectedClockSourceSilenceFailsAtTheOriginalPublicationDeadline() async throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "task22-progressive-h264-aac-16s.ts", withExtension: nil))
        let server = try Task22LatePublicationFixtureServer(fileURL: file)
        let clock = ManualPlaybackClock(90_000_000_000)
        let failureArrived = HLSBackendAsyncSignal()
        let authority = try SystemHLSMediaGraphAuthority(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 22_205),
            publicationDeadlineNanoseconds: 30_000_000_000,
            publicationClock: clock,
            failureSink: { _ in failureArrived.signal() })
        let publication = authority.publicationForTesting
        let gate = Task22LatePublicationReceiveGate()
        publication.installBeforeReceiveForTesting { object in gate.receive(object) }
        let assembler = HLSMediaGraphAssembler(sourceURL: server.sourceURL,
            applicationLedger: HLSDeliveryApplicationChargeLedger(),
            demuxer: FFmpegDemuxer(timeoutUS: 120_000_000),
            graph: SystemHLSDeliveryGraph(authority: authority))
        do {
            _ = try await assembler.startUntilPlayablePrefix()
            let publisher = try XCTUnwrap(publication.publisher)
            let originalTicket = publisher.ticket
            XCTAssertEqual(originalTicket.absoluteDeadline, 120_000_000_000)
            clock.set(119_999_999_999)
            clock.fireDeadlineTimerEarly()
            await Task.yield()
            XCTAssertNil(authority.failureDiagnostic)
            XCTAssertEqual(publisher.ticket, originalTicket)
            clock.advance(nanoseconds: 1)
            if authority.failureDiagnostic == nil {
                _ = await failureArrived.wait(timeout: .seconds(2))
            }
            let failure = try XCTUnwrap(authority.failureDiagnostic,
                "No new callback is required to enforce the original publication deadline")
            XCTAssertTrue(failure.summary.contains("deadlineExceeded"), failure.summary)
            XCTAssertEqual(publisher.visible?.publicationSequence, 1)
            XCTAssertFalse(clock.hasScheduledDeadlineTimer)
            XCTAssertFalse(server.hasSentSourceEOF)
        } catch {
            XCTFail("The original live deadline was not observed: \(error)")
        }
        gate.release()
        server.stop()
        let retired = await assembler.retireAndAwaitReceipt()
        XCTAssertTrue(retired)
    }

    func testLatePublicationFixtureHasFifteenSecondEligibleTimeline() throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "task22-progressive-h264-aac-16s.ts", withExtension: nil))
        let server = try Task22BundledHTTPFixtureServer(fileURL: file)
        defer { server.stop() }
        let recorder = DemuxEventRecorder()
        let demuxer = FFmpegDemuxer()
        try demuxer.start(url: server.sourceURL, sink: recorder.record)
        defer { demuxer.cancel() }
        let events = recorder.waitForTerminal(timeout: 10)
        XCTAssertTrue(events.contains { if case .endOfStream = $0 { true } else { false } })
        let videoPackets = events.compactMap { event -> DemuxPacket? in
            guard case .packet(let packet) = event, case .video = packet.codec else { return nil }
            return packet
        }
        XCTAssertEqual(videoPackets.count, 400)
        let first = try XCTUnwrap(videoPackets.first)
        let sourceStart = try ExactMediaTime(first.presentationTimeStamp)
        let idrs = videoPackets.filter { $0.isKey }
        XCTAssertEqual(idrs.count, 16)
        let expectedOrigin = try sourceStart.adding(.init(value: 1, timescale: 1))
        XCTAssertEqual(try ExactMediaTime(XCTUnwrap(idrs.dropFirst().first).presentationTimeStamp), expectedOrigin)
        // Eight progressive observations are required before origin admission.
        // The first IDR precedes that evidence (and the first AAC format), so the
        // next one-second GOP begins the eligible 15s interval, not a 16s interval.
        let timeline = HLSTimelineCoordinator()
        var origins: [MediaOriginReceipt] = []
        var terminal: [HLSTimelineTerminal] = []
        var videoCount = 0
        var normalizedEnd = ExactMediaTime(value: 0, timescale: 1)
        for event in events {
            for emission in try timeline.consume(event) {
                switch emission {
                case .originEstablished(let origin): origins.append(origin)
                case .terminal(let value): terminal.append(value)
                case .videoSample(let sample):
                    videoCount += 1
                    let end = try sample.timing.presentationTimeStamp.adding(XCTUnwrap(sample.timing.duration))
                    if try HLSChecked.compare(end, normalizedEnd) > 0 { normalizedEnd = end }
                default: break
                }
            }
        }
        XCTAssertEqual(origins.count, 1)
        XCTAssertEqual(origins.first?.sourceTime, expectedOrigin)
        XCTAssertEqual(origins.first?.effectiveStart, ExactMediaTime(value: 10, timescale: 1))
        XCTAssertEqual(videoCount, 375)
        XCTAssertEqual(normalizedEnd, .init(value: 25, timescale: 1))
        XCTAssertEqual(terminal, [.endOfStream])
    }

    func testSelectedLiveWakeCannotFailACompletedGenuineNaturalEOF() async throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "task22-progressive-h264-aac-16s.ts", withExtension: nil))
        let server = try Task22LatePublicationFixtureServer(fileURL: file, sendEntireBodyWithoutEOF: true)
        let clock = ManualPlaybackClock(90_000_000_000)
        let authority = try SystemHLSMediaGraphAuthority(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 22_206),
            publicationClock: clock)
        let publication = authority.publicationForTesting
        let assembler = HLSMediaGraphAssembler(sourceURL: server.sourceURL,
            applicationLedger: HLSDeliveryApplicationChargeLedger(),
            demuxer: FFmpegDemuxer(timeoutUS: 120_000_000),
            graph: SystemHLSDeliveryGraph(authority: authority))
        let wake = Task22SelectedLiveWakeGate()
        do {
            _ = try await assembler.startUntilPlayablePrefix()
            let publisher = try XCTUnwrap(publication.publisher)
            print("EOF_WAKE_INITIAL sequence=\(publisher.visible?.publicationSequence ?? 0) media=\(String(describing: publisher.visible?.media.mapValues { $0.logicalSequences })) coverage=\(String(describing: publisher.visible?.coverage))")
            let video = try XCTUnwrap(publication.declaration?.video?.participantID)
            try assertLateFixtureCoverage(try XCTUnwrap(publisher.visible), video: video,
                logicalSequences: Array(0...5))
            // The real timeline-origin contract above proves 15 eligible seconds:
            // initial six segments, eight live commits, then one EOF commit.
            for expected in UInt64(1)..<9 {
                let pending = try await waitForLiveTestCondition { publisher.pendingLogicalSequenceCount > 0 }
                XCTAssertTrue(pending, "expected=\(expected) sequence=\(publisher.visible?.publicationSequence ?? 0) media=\(String(describing: publisher.visible?.media.mapValues { $0.logicalSequences })) failure=\(String(describing: authority.failureDiagnostic))")
                clock.advance(nanoseconds: 1_000_000_000)
                let published = try await waitForLiveTestCondition {
                    publisher.visible?.publicationSequence == expected + 1
                }
                XCTAssertTrue(published)
            }
            XCTAssertEqual(publisher.visible?.publicationSequence, 9)
            try assertLateFixtureCoverage(try XCTUnwrap(publisher.visible), video: video,
                logicalSequences: Array(8...13), publishedSequences: Array(7...13))
            XCTAssertEqual(publisher.pendingLogicalSequenceCount, 0,
                "The genuine source has 15 eligible seconds and leaves only its unsealed final segment")
            publication.installLiveWakeObserverForTesting(
                before: { wake.beforeEntry() }, after: { wake.afterEntry() })
            wake.arm()
            // Select a real live timer callback at its original deadline, but hold
            // it outside graph. The terminal segment's gate is already due.
            clock.set(UInt64(try XCTUnwrap(publisher.ticket.absoluteDeadline)))
            let selected = await Task.detached { wake.waitUntilSelected() }.value
            XCTAssertTrue(selected)
            server.finishBody() // Real demux EOF, encoder drain and terminal writer authorities.
            try await assembler.finishAtNaturalEOF()
            let final = try XCTUnwrap(publisher.visible)
            print("EOF_WAKE_FINAL sequence=\(final.publicationSequence) media=\(final.media.mapValues { $0.logicalSequences }) coverage=\(final.coverage)")
            XCTAssertTrue(final.media.values.allSatisfy { $0.isFinal && $0.text.contains("#EXT-X-ENDLIST") })
            XCTAssertEqual(final.publicationSequence, 10, "Exactly one final commit follows the nine live publications")
            try assertLateFixtureCoverage(final, video: video, logicalSequences: Array(9...14))
            XCTAssertNil(authority.failureDiagnostic)
            wake.release()
            let completed = await Task.detached { wake.waitUntilCompleted() }.value
            XCTAssertTrue(completed)
            XCTAssertFalse(wake.didTimeout)
            XCTAssertNil(authority.failureDiagnostic,
                "A live closure selected before EOF cannot turn successful ENDLIST into a closed-clock failure")
            XCTAssertEqual(publisher.visible?.publicationSequence, final.publicationSequence)
            XCTAssertFalse(clock.hasScheduledDeadlineTimer)
            XCTAssertEqual(publication.store?.capacityWaiterCount, 0)
        } catch {
            XCTFail("Selected-live/real-EOF interleaving did not complete: \(error)")
        }
        wake.release()
        server.stop()
        let retired = await assembler.retireAndAwaitReceipt()
        XCTAssertTrue(retired)
    }

    func testProductionCapacityReleasePublishesOnceThroughTheGraphOwnedTimer() async throws {
        try await checkProductionCapacityWake(.publish)
    }

    func testProductionCapacitySelectedWakeCannotPublishAfterRetirement() async throws {
        try await checkProductionCapacityWake(.retire)
    }

    func testProductionCapacitySelectedWakeCannotReplaceTheFirstGraphFailure() async throws {
        try await checkProductionCapacityWake(.failure)
    }

    func testProductionCapacitySelectedWakeStaysRevokedAcrossGenuineEOFHandoff() async throws {
        try await checkProductionCapacityWake(.naturalEnd)
    }

    func testProductionAirPlayPublishesMediaInformationThroughControllerToPresentation() async throws {
        let fixture = try makeProductionFixture(named: "task22-progressive-h264-aac-16s.ts")
        defer { fixture.server?.stop() }
        let factory = AudioReviewProductionBackendFactory()
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let owner = try PlaybackAudioSessionOwner(registry: registry,
            sdk: FakeAudioSessionSDK(initialPorts: .airPlay))
        let routes = PlaybackAudioRouteService(registry: registry, owner: owner)
        let controller = PlaybackController(registry: registry, audioSessionOwner: owner,
            routeService: routes, backendFactory: factory)
        let stream = await controller.playbackMediaInformation()
        let information = PlaybackStreamRecorder<PlaybackMediaInformation?>()
        let mediaArrived = HLSBackendAsyncSignal()
        let collector = Task {
            for await value in stream {
                information.append(value)
                if value != nil { mediaArrived.signal() }
            }
        }
        defer { collector.cancel() }
        let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "homepod-metadata",
            streamURL: fixture.source, title: "Progressive HomePod fixture")

        await controller.play(request)
        do {
            let state = await controller.currentStateForTesting
            XCTAssertEqual(registry.outputResourceContextSnapshot()?.prepared, true,
                "The real HLS startup must remain successful: \(state)")
            XCTAssertEqual(state, .playing(request))
            XCTAssertNotNil(factory.backend, "AirPlay must use the real HLS backend")
            XCTAssertFalse(factory.backend?.isAudioOnly ?? true)

            if !information.snapshot.contains(where: { $0 != nil }) {
                _ = await mediaArrived.wait(timeout: .seconds(3))
            }
            let published = try XCTUnwrap(information.snapshot.compactMap { $0 }.last,
                "Playing HLS must supply the controller's public media stream instead of leaving the UI detecting")
            XCTAssertEqual(published.width, 1_280)
            XCTAssertEqual(published.height, 720)
            XCTAssertEqual(published.scanMode, .progressive)
            XCTAssertEqual(published.sourceFrameRate, MediaRational(num: 25, den: 1))
            XCTAssertEqual(published.outputFrameRate, 25)
            XCTAssertFalse(published.isSmoothMotionEnhanced)
            XCTAssertNil(factory.backend?.routedTransportForTesting,
                "This legacy factory supplies no original source-routing owner")
            XCTAssertEqual(published.airPlayOutputMode, .audioTranscode,
                "A valid legacy generated prefix must remain projectable without a source-routing owner")
            XCTAssertEqual(PlaybackMediaInformationPresentation(information: published).airPlayOutputText,
                "AirPlay输出方式：音频转码")
            XCTAssertEqual(PlaybackMediaInformationPresentation(information: published).visualText,
                "1280×720p · 25 fps")
        } catch {
            await controller.stop()
            await registry.joinOwnedTerminalCleanup()
            throw error
        }
        await controller.stop()
        await registry.joinOwnedTerminalCleanup()
        XCTAssertNil(registry.outputResourceContextSnapshot())
    }

    func testProductionHLSPauseJoinsAlreadyStartedSuspendBeforeReplayingMediaInformation() async throws {
        try await checkProductionHLSJoinsStartedSuspendBeforeMetadataReplay(routeLoss: false)
    }

    func testProductionHLSRouteLossJoinsAlreadyStartedSuspendBeforeMetadataRefresh() async throws {
        try await checkProductionHLSJoinsStartedSuspendBeforeMetadataReplay(routeLoss: true)
    }

    func testProductionHLSAdmissibleRetainedPauseReplaysMediaWithoutActivation() async throws {
        let fixture = try makeProductionFixture(named: "task22-progressive-h264-aac-16s.ts")
        defer { fixture.server?.stop() }
        try await withProductionMediaController { controller, registry, _, _ in
            let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "paused-route-metadata",
                streamURL: fixture.source, title: "Paused route recovery")
            await controller.play(request)
            let lifecycle = try XCTUnwrap(registry.outputResourceContextSnapshot()?.interval?.outputLifecycle)
            await controller.setPaused(true)
            let pausedState = await controller.currentStateForTesting
            XCTAssertEqual(pausedState, .paused(request))
            XCTAssertEqual(registry.outputResourceContextSnapshot()?.prepared, true)
            XCTAssertNil(registry.outputResourceContextSnapshot()?.owner)
            // Keep the original route authority admissible. This exercises the
            // retained-pause helper, not physical empty-to-AirPlay restoration.
            // The physical pause already settled; do not issue a second suspend
            // against its consumed output interval merely to change UI state.
            await controller.publishRouteRecovering(request: request)
            await controller.invalidatePreparedMediaInformation(for: lifecycle)
            let cleared = await self.currentMediaInformation(controller)
            XCTAssertNil(cleared)
            await controller.resumeActiveOutputFromRouteRecovery()
            let information = await self.currentMediaInformation(controller)
            XCTAssertEqual(information?.width, 1_280,
                "Retained route recovery must replay a refresh lost to the pause owner without activating")
            let state = await controller.currentStateForTesting
            XCTAssertEqual(state, .paused(request))
            XCTAssertNil(registry.outputResourceContextSnapshot()?.interval)
        }
    }

    func testProductionHLSFailedReplacementDoesNotRepublishRetiredMediaInformation() async throws {
        let first = try makeProductionFixture(named: "task22-progressive-h264-aac-16s.ts")
        let short = try makeProductionFixture(named: "task22-progressive-h264-aac-0.8s-short.ts")
        defer { first.server?.stop(); short.server?.stop() }
        try await withProductionMediaController { controller, registry, _, _ in
            await controller.play(.init(sourceProfileID: UUID(), channelID: "metadata-good",
                streamURL: first.source, title: "Good"))
            let old = try XCTUnwrap(registry.outputResourceContextSnapshot()?.interval?.outputLifecycle)
            await controller.play(.init(sourceProfileID: UUID(), channelID: "metadata-short",
                streamURL: short.source, title: "Short"))
            let state = await controller.currentStateForTesting
            guard case .failed = state else { return XCTFail("The real short source must fail prepare: \(state)") }
            await controller.refreshPreparedMediaInformation(for: old)
            let information = await self.currentMediaInformation(controller)
            XCTAssertNil(information)
            XCTAssertNil(registry.preparedHLSMediaInformation(for: old))
        }
    }

    func testProductionHLSPrepareWhilePausedPublishesButCanceledPrepareDoesNot() async throws {
        let fixture = try makeProductionFixture(named: "task22-progressive-h264-aac-16s.ts")
        defer { fixture.server?.stop() }
        for cancelPreparation in [false, true] {
            let gate = HLSMediaInformationPrefixGate()
            let factory = AudioReviewProductionBackendFactory(factory: SystemPlaybackBackendFactory(
                hlsGraphFactory: { source, invocation, ledger, failureSink in
                    let authority = try SystemHLSMediaGraphAuthority(
                        lifecycle: invocation.outputLifecycleEpoch, failureSink: failureSink)
                    return HLSMediaGraphAssembler(sourceURL: source, applicationLedger: ledger,
                        graph: HLSMediaInformationGatedGraph(
                            graph: SystemHLSDeliveryGraph(authority: authority), gate: gate))
                }))
            try await withProductionMediaController(factory: factory) { controller, registry, _, _ in
                let request = PlaybackRequest(sourceProfileID: UUID(), channelID: "metadata-prepare-race",
                    streamURL: fixture.source, title: "Prepare race")
                let play = Task { await controller.play(request) }
                defer { gate.release(); play.cancel() }
                _ = await gate.waitUntilWaiting(timeout: .seconds(15))
                XCTAssertTrue(gate.isWaiting, "Wait for an actual playable prefix, not a synthetic ready event")
                XCTAssertFalse(registry.outputResourceContextSnapshot()?.prepared ?? true)
                if cancelPreparation {
                    let stop = Task { await controller.stop() }
                    _ = try await waitUntilBackendCondition(timeout: .seconds(3), pollInterval: .milliseconds(5)) {
                        registry.outputResourceContextSnapshot()?.owner != nil
                    }
                    XCTAssertNotNil(registry.outputResourceContextSnapshot()?.owner)
                    gate.release()
                    await play.value
                    await stop.value
                    let information = await self.currentMediaInformation(controller)
                    XCTAssertNil(information)
                } else {
                    await controller.setPaused(true)
                    gate.release()
                    await play.value
                    let state = await controller.currentStateForTesting
                    XCTAssertEqual(state, .paused(request))
                    let information = await self.currentMediaInformation(controller)
                    XCTAssertEqual(information?.width, 1_280,
                        "A paused prepare must publish without relying on activation")
                    XCTAssertNil(registry.outputResourceContextSnapshot()?.interval)
                }
            }
        }
    }

    func testProductionHLSAutomaticReplacementInvalidatesMediaBeforeRetirement() async throws {
        let fixture = try makeProductionFixture(named: "task22-progressive-h264-aac-16s.ts")
        defer { fixture.server?.stop() }
        try await withProductionMediaController { controller, registry, factory, _ in
            await controller.play(.init(sourceProfileID: UUID(), channelID: "metadata-auto-replacement",
                streamURL: fixture.source, title: "Automatic replacement"))
            let old = try XCTUnwrap(registry.outputResourceContextSnapshot()?.interval?.outputLifecycle)
            let information = await self.currentMediaInformation(controller)
            XCTAssertEqual(information?.width, 1_280)
            let backend = try XCTUnwrap(factory.backend)
            let authority = try XCTUnwrap(backend.backendPublicationReplacementAuthoritySlot.currentAuthority())
            let clearedSignal = HLSBackendAsyncSignal()
            let mediaStream = await controller.playbackMediaInformation()
            let observer = Task {
                for await value in mediaStream {
                    if value == nil {
                        clearedSignal.signal()
                        break
                    }
                }
            }
            defer { observer.cancel() }
            XCTAssertTrue(authority.requestReplacement(), "Use the actual Registry-signed replacement authority")
            _ = await clearedSignal.wait(timeout: .seconds(3))
            let observed = await self.currentMediaInformation(controller)
            XCTAssertNil(observed,
                "The registered replacement runner must invalidate even if later retirement or handoff fails")
            XCTAssertNil(registry.preparedHLSMediaInformation(for: old))
            await controller.refreshPreparedMediaInformation(for: old)
            let afterOldRefresh = await self.currentMediaInformation(controller)
            XCTAssertNil(afterOldRefresh)
        }
    }

    func testProductionHLSStopDuringReplacementPrefixJoinsAfterUnclaimedSuspendTimeout() async throws {
        let fixture = try makeProductionFixture(named: "task22-progressive-h264-aac-16s.ts")
        defer { fixture.server?.stop() }
        let gate = HLSMediaInformationPrefixGate(bypassingFirstWaits: 1)
        defer { gate.release() }
        let factory = AudioReviewProductionBackendFactory(factory: SystemPlaybackBackendFactory(
            hlsGraphFactory: { source, invocation, ledger, failureSink in
                let authority = try SystemHLSMediaGraphAuthority(
                    lifecycle: invocation.outputLifecycleEpoch, failureSink: failureSink)
                return HLSMediaGraphAssembler(sourceURL: source, applicationLedger: ledger,
                    graph: HLSMediaInformationGatedGraph(
                        graph: SystemHLSDeliveryGraph(authority: authority), gate: gate))
            }))
        try await withProductionMediaController(factory: factory) { controller, registry, factory, _ in
            // Release the prefix before this fixture's error path begins its own Stop.
            defer { gate.release() }
            await controller.play(.init(sourceProfileID: UUID(), channelID: "replacement-stop-deadline",
                streamURL: fixture.source, title: "Replacement stop deadline"))
            let old = try XCTUnwrap(registry.outputResourceContextSnapshot()?.interval?.outputLifecycle)
            let backend = try XCTUnwrap(factory.backend)
            let authority = try XCTUnwrap(backend.backendPublicationReplacementAuthoritySlot.currentAuthority())
            XCTAssertTrue(authority.requestReplacement())
            _ = await gate.waitUntilWaiting(timeout: .seconds(15))
            XCTAssertTrue(gate.isWaiting, "Hold the actual successor prefix before AVPlayer installation")
            let preparing = try XCTUnwrap(registry.outputResourceContextSnapshot())
            let prepare = try XCTUnwrap(preparing.sourceTask)
            XCTAssertFalse(preparing.prepared)
            XCTAssertNil(preparing.interval)
            let stop = Task { await controller.stop() }
            _ = try await waitUntilBackendCondition(timeout: .seconds(3), pollInterval: .milliseconds(5)) {
                registry.outputResourceContextSnapshot()?.suspendTimedOut == true
            }
            let timedOut = try XCTUnwrap(registry.outputResourceContextSnapshot())
            let suspend = try XCTUnwrap(timedOut.suspend)
            XCTAssertTrue(timedOut.suspendTimedOut, "Keep the real one-second suspend deadline")
            XCTAssertTrue(timedOut.suspendRequiresRetirement)
            XCTAssertFalse(timedOut.suspendConfirmed)
            XCTAssertFalse(timedOut.retirementConfirmed)
            XCTAssertEqual(registry.phase(of: suspend.task), .terminal(.canceled))
            XCTAssertEqual(registry.phase(of: prepare), .cancelRequested,
                "Timeout must retain the physically blocked successor prepare")
            XCTAssertNotEqual(suspend.lifecycle, old)
            XCTAssertNil(registry.preparedHLSMediaInformation(for: old))
            gate.release()
            await stop.value
            await registry.joinOwnedTerminalCleanup()
            XCTAssertNil(registry.outputResourceContextSnapshot(),
                "The successor's real prepare-failure retirement must finish cleanup after its physical join")
        }
    }

    func testRealHLSReplacementSnapshotsAreScopedToProducingOutputLifecycle() async throws {
        let fixture = try makeProductionFixture(named: "task22-progressive-h264-aac-16s.ts")
        defer { fixture.server?.stop() }
        let first = AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 22_201)
        let second = OutputLifecycleEpoch(backendIdentity: first.backendIdentity, outputNonce: 22_202)
        var previous: HLSOutputItemBundle?
        for lifecycle in [first, second] {
            let authority = try SystemHLSMediaGraphAuthority(lifecycle: lifecycle)
            let assembler = HLSMediaGraphAssembler(sourceURL: fixture.source,
                applicationLedger: HLSDeliveryApplicationChargeLedger(),
                graph: SystemHLSDeliveryGraph(authority: authority))
            let bundle = HLSOutputItemBundle(
                startProducer: { try await assembler.startUntilPlayablePrefix() },
                retireProducer: { await assembler.retireAndAwaitReceipt() })
            XCTAssertNil(bundle.preparedMediaInformation(for: lifecycle))
            do {
                try await bundle.prepareProducer()
                let snapshot = try XCTUnwrap(bundle.preparedMediaInformation(for: lifecycle))
                XCTAssertEqual(snapshot.information?.width, 1_280)
                XCTAssertEqual(snapshot.information?.sourceFrameRate, MediaRational(num: 25, den: 1))
                XCTAssertEqual(snapshot.information?.airPlayOutputMode, .audioTranscode)
                XCTAssertNil(bundle.preparedMediaInformation(for: lifecycle == first ? second : first),
                    "A new graph can restart demux generation zero but cannot reuse an output lifecycle")
                XCTAssertNil(previous?.preparedMediaInformation(for: first))
            } catch {
                _ = await bundle.retireProducerGraph()
                throw error
            }
            // Production's coordinator retires the preparation history before
            // the producer graph. Keep the stale bundle alias, not its active
            // singleton history domain, while the successor creates a prefix.
            let evidence = try XCTUnwrap(bundle.replacement.evidenceSource as? LoopbackAVPlayerPreparationEvidenceSource)
            evidence.retirePreparation()
            let retired = await bundle.retireProducerGraph()
            XCTAssertTrue(retired)
            XCTAssertNil(bundle.preparedMediaInformation(for: lifecycle))
            previous = bundle
        }
    }
}
