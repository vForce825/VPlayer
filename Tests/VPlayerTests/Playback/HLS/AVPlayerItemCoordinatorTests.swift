// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import AVFoundation
import AudioToolbox
import CoreVideo
import Darwin
import VideoToolbox
import XCTest
import VPlayerCore
@testable import VPlayerPlayback

@MainActor

final class AVPlayerItemCoordinatorTests: AVPlayerItemCoordinatorTestCase {
    func testCanceledHeldPrefixCannotInstallAndJoinsProducerRetirement() async throws {
        let forwarding = Task27HLSBackendForwarder()
        let graph = try OutputGraphFixture(backendObject: forwarding)
        let fixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: graph.lifecycle, audioOnly: true)
        let transport = Task21LogTransportOwner(fixture: fixture)
        addTeardownBlock { try await transport.retire() }
        let driver = Task21FakeDriver()
        let coordinator = try AVPlayerItemCoordinator(driver: driver, evidenceSource: fixture.source,
            backendPublicationReplacementAuthoritySlot: forwarding.backendPublicationReplacementAuthoritySlot)
        let gate = Task21RetirementCompletionGate()
        defer { gate.release() }
        let builder = Task21HeldPrefixBundleBuilder(replacement: .init(
            request: fixture.request, evidenceSource: fixture.source), gate: gate,
            retireProducer: {
                do { try await transport.retire(); return true }
                catch { XCTFail("Held prefix transport did not retire: \(error)"); return false }
            })
        let backend = HLSAVPlayerPlaybackBackend(identity: graph.lifecycle.backendIdentity,
            coordinator: coordinator, bundleBuilder: builder,
            replacementSlot: forwarding.backendPublicationReplacementAuthoritySlot)
        forwarding.attach(backend)
        let source = try XCTUnwrap(graph.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(graph.registry.startOutputPrepareOperation(source))
        let deadline = ContinuousClock.now + .seconds(2)
        while !gate.isWaiting, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(gate.isWaiting, "Hold the original cancellation-insensitive prefix return")
        XCTAssertEqual(driver.installCount, 0)
        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let owner = try XCTUnwrap(graph.coordinator.begin(contextNonce: context.contextNonce,
            reason: .stop, at: graph.registry.clock.nowNanoseconds, teardown: true))
        let receiver = Task21FinalEOSCleanupReceiver(registry: graph.registry, audioLane: graph.lane)
        XCTAssertTrue(graph.registry.startOwnedTerminalCleanup(owner: owner, receiver: receiver,
            terminalState: .stopped))
        gate.release()
        _ = await graph.registry.joinOutputBackendOperation(source)
        await graph.registry.joinOwnedTerminalCleanup(session: context.sessionIdentity)
        try receiver.result()
        XCTAssertEqual(driver.installCount, 0, "A revoked prepare must never install its late prefix")
        XCTAssertEqual(driver.playCallCount, 0)
        XCTAssertNil(driver.currentItemIdentity)
        XCTAssertNil(graph.registry.ownedResourceSnapshot(), "Join actual retirement, not a cancellation marker")
    }

    func testRealAACSeedWriterInputPreservesCoalescedPacketTimingAndTrimMetadata() async throws {
        // Exercise the exact cached-and-rebuilt input used by coordinator fixtures,
        // before AVAssetWriter can obscure a header-copy failure behind batch cleanup.
        // A wrapper that reconstructs different timing, trims or packet metadata must
        // fail here even when the encoded bytes and nominal audio format still match.
        let layouts: [[RenditionChannelLabel]] = [[.l, .r], [.c, .l, .r, .ls, .rs, .lfe]]
        for labels in layouts {
            let input = try await Task21RealAACSeed.makeEncodedInput(layoutLabels: labels)
            XCTAssertGreaterThan(input.buffers.count, 1)
            XCTAssertEqual(input.outputTimings.count, input.buffers.count)
            for (index, source) in input.buffers.enumerated() {
                let context = "channels=\(labels.count) bucket=\(index)"
                let wrapped = try SampleBufferBuilder.makeWriterInputSample(
                    source, lifetime: WriterInputLifetime(),
                    outputTiming: input.outputTimings[index])
                XCTAssertFalse(ObjectIdentifier(wrapped) == ObjectIdentifier(source), "\(context) independent header")
                XCTAssertTrue(CMSampleBufferGetFormatDescription(wrapped).map(ObjectIdentifier.init)
                    == CMSampleBufferGetFormatDescription(source).map(ObjectIdentifier.init), "\(context) format identity")
                let count = CMSampleBufferGetNumSamples(source)
                XCTAssertGreaterThan(count, 1, context)
                XCTAssertEqual(CMSampleBufferGetNumSamples(wrapped), count, context)

                func assertTime(_ actual: CMTime, _ expected: CMTime, _ field: String) {
                    XCTAssertEqual(actual.value, expected.value, "\(context) \(field) value")
                    XCTAssertEqual(actual.timescale, expected.timescale, "\(context) \(field) timescale")
                    XCTAssertEqual(actual.flags, expected.flags, "\(context) \(field) flags")
                    XCTAssertEqual(actual.epoch, expected.epoch, "\(context) \(field) epoch")
                }
                assertTime(CMSampleBufferGetDuration(wrapped), CMSampleBufferGetDuration(source), "duration")
                assertTime(CMSampleBufferGetPresentationTimeStamp(wrapped),
                    CMSampleBufferGetPresentationTimeStamp(source), "pts")
                assertTime(CMSampleBufferGetDecodeTimeStamp(wrapped),
                    CMSampleBufferGetDecodeTimeStamp(source), "dts")
                assertTime(CMSampleBufferGetOutputPresentationTimeStamp(wrapped),
                    CMSampleBufferGetOutputPresentationTimeStamp(source), "output-pts")
                assertTime(CMSampleBufferGetOutputDuration(wrapped),
                    CMSampleBufferGetOutputDuration(source), "output-duration")
                for packet in 0..<count {
                    var expected = CMSampleTimingInfo()
                    var actual = CMSampleTimingInfo()
                    XCTAssertEqual(CMSampleBufferGetSampleTimingInfo(source, at: packet,
                        timingInfoOut: &expected), noErr, context)
                    XCTAssertEqual(CMSampleBufferGetSampleTimingInfo(wrapped, at: packet,
                        timingInfoOut: &actual), noErr, context)
                    assertTime(actual.duration, expected.duration, "packet[\(packet)].duration")
                    assertTime(actual.presentationTimeStamp, expected.presentationTimeStamp, "packet[\(packet)].pts")
                    assertTime(actual.decodeTimeStamp, expected.decodeTimeStamp, "packet[\(packet)].dts")
                    XCTAssertEqual(CMSampleBufferGetSampleSize(wrapped, at: packet),
                        CMSampleBufferGetSampleSize(source, at: packet), context)
                }
                for mode in [kCMAttachmentMode_ShouldPropagate, kCMAttachmentMode_ShouldNotPropagate] {
                    XCTAssertTrue(CMCopyDictionaryOfAttachments(allocator: kCFAllocatorDefault,
                        target: wrapped, attachmentMode: mode).map { $0 as NSDictionary }
                        == CMCopyDictionaryOfAttachments(allocator: kCFAllocatorDefault,
                            target: source, attachmentMode: mode).map { $0 as NSDictionary },
                        "\(context) attachmentMode=\(mode) attachments differ")
                }
                for key in [kCMSampleBufferAttachmentKey_TrimDurationAtStart,
                            kCMSampleBufferAttachmentKey_TrimDurationAtEnd] {
                    let expected = Task21RealAACSeed.trimTime(source, key: key)
                    let actual = Task21RealAACSeed.trimTime(wrapped, key: key)
                    XCTAssertEqual(actual == nil, expected == nil, context)
                    if let actual, let expected { assertTime(actual, expected, key as String) }
                }
                XCTAssertTrue(CMSampleBufferGetSampleAttachmentsArray(wrapped,
                    createIfNecessary: false).map { $0 as NSArray }
                    == CMSampleBufferGetSampleAttachmentsArray(source,
                        createIfNecessary: false).map { $0 as NSArray }, "\(context) sample attachments differ")
                XCTAssertTrue(try nativeSamplePayloadDigest(XCTUnwrap(CMSampleBufferGetDataBuffer(wrapped)))
                    == nativeSamplePayloadDigest(XCTUnwrap(CMSampleBufferGetDataBuffer(source))),
                    "\(context) payload digests differ")
            }
        }
    }

    func testInstallConfiguresPausedLiveItemAndNeverRequestsPositiveRate() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare()
        XCTAssertEqual(harness.driver.rate, 0)
        XCTAssertTrue(harness.driver.automaticallyWaitsToMinimizeStalling)
        XCTAssertEqual(harness.driver.preferredForwardBufferDuration, 3)
        XCTAssertTrue(harness.driver.canUseNetworkResourcesForLiveStreamingWhilePaused)
        XCTAssertEqual(harness.driver.playCallCount, 0)
    }

    func testPrepareSelectsLatestCommonBoundaryAtOrBeforeLiveEdgeMinusThreeSeconds() async throws {
        let mapping = PlayerItemTimelineMapping(
            effectiveSourceOrigin: Task21Fixtures.time(0),
            effectivePlaybackHorizon: Task21Fixtures.time(7.25),
            commonSampleBoundaries: [3.0, 4.0, 4.24, 4.26].map(Task21Fixtures.time))
        XCTAssertEqual(try mapping.latestBoundary(
            withLead: Task21Fixtures.time(3)), Task21Fixtures.time(4.24))
        XCTAssertEqual(try mapping.playerItemTime(
            for: Task21Fixtures.time(4.24)), Task21Fixtures.time(4.24))
    }

    func testPrepareRequiresSamePreparedPlayheadAcrossReadySeekLoadedRangesCoverageAndPreroll() async throws {
        let harness = try await Task21Harness()
        let prepared = try await harness.prepare()
        XCTAssertEqual(Set(harness.driver.observedPlayheads), [prepared.identity])
        XCTAssertEqual(Set(harness.evidence.observedPlayheads), [prepared.identity])
        try await harness.shutdown()
    }

    func testPrepareKeepsProducingWhenNoCommonBoundaryOrCoverageIsShort() async throws {
        for mutation in [Task21PrepareMutation.noCommonBoundary, .shortCoverage] {
            let harness = try await Task21Harness(prepareMutation: mutation)
            await XCTAssertThrowsErrorAsync(try await harness.prepare()) {
                XCTAssertEqual($0 as? AVPlayerItemCoordinatorFailure, .insufficientCoverage)
            }
            XCTAssertEqual(harness.driver.playCallCount, 0)
            XCTAssertEqual(harness.coordinator.phase, .preparing)
            try await harness.shutdown()
        }
    }

    func testPrepareWaitsForCompletedHTTPBodyAfterLoadedRangeBecomesVisible() async throws {
        let harness = try await Task21Harness()
        harness.evidence.deferCoverageUntilAwaited = true

        let prepared = try await harness.prepare()

        XCTAssertEqual(prepared.item, harness.item)
        XCTAssertEqual(harness.evidence.awaitedCoverageCount, 2)
        XCTAssertEqual(harness.driver.prerollCallCount, 1)
        try await harness.shutdown()
    }

    func testPrepareRejectsMissingRenditionHeadOnlyIncompleteBodyAndIdentityMismatchTable() async throws {
        for mutation in [Task21PrepareMutation.missingRendition, .headOnly, .incompleteBody,
                         .wrongDigest, .wrongLifecycle, .wrongItemGeneration, .wrongMediaEpoch] {
            let harness = try await Task21Harness(prepareMutation: mutation)
            await XCTAssertThrowsErrorAsync(try await harness.prepare(), "\(mutation)")
            XCTAssertEqual(harness.driver.playCallCount, 0, "\(mutation)")
            try await harness.shutdown()
        }
    }

    func testPrepareRejectsSeekAndLoadedRangeBoundaryMinusExactPlusOneTick() async throws {
        for mutation in [Task21PrepareMutation.seekBeforeOneTick, .seekAfterOneTick,
                         .loadedStartAfterOneTick, .loadedEndBeforeOneTick] {
            let harness = try await Task21Harness(prepareMutation: mutation)
            await XCTAssertThrowsErrorAsync(try await harness.prepare(), "\(mutation)")
            XCTAssertEqual(harness.driver.prerollCallCount, 0, "\(mutation)")
            try await harness.shutdown()
        }
        let exact = try await Task21Harness(prepareMutation: .exactBoundaries)
        _ = try await exact.prepare()
        try await exact.shutdown()
    }

    func testSelectedRenditionBindsOnFirstCompletedAudioMediaBodyAndSameRenditionDoesNotRevise() async throws {
        let harness = try await Task21Harness()
        harness.evidence.completedRenditions = [.init(rawValue: 2)]
        _ = try await harness.prepare()
        let revision = harness.coordinator.selectionRevision
        XCTAssertEqual(harness.coordinator.selectedRenditions, [.init(rawValue: 2)])
        harness.evidence.completedRenditions = [.init(rawValue: 2)]
        for _ in 0..<4 { await Task.yield() }
        XCTAssertEqual(harness.coordinator.selectionRevision, revision)
    }

    func testConflictingRenditionAtEveryPrepareFenceInvalidatesOnceAndPreventsActivation() async throws {
        for fence in AVPlayerPreparationFence.allCases {
            let harness = try await Task21Harness()
            harness.driver.conflictingRenditionFence = fence
            await XCTAssertThrowsErrorAsync(try await harness.prepare(), "\(fence)")
            XCTAssertEqual(harness.coordinator.invalidationCount, 1, "\(fence)")
            XCTAssertEqual(harness.driver.playCallCount, 0, "\(fence)")
            try await harness.shutdown()
        }
    }

    func testAccessLogAndNonAudioURIsNeverBindOrInvalidateSelection() async throws {
        let harness = try await Task21Harness(completeMediaBodies: false)
        addTeardownBlock { try await harness.shutdown() }
        XCTAssertTrue(harness.coordinator.selectedRenditions.isEmpty,
            "The fixture must start before any audio media body selects a rendition")
        for uri in Task21Fixtures.uninformativeURIs {
            harness.coordinator.observeAccessLogURI(uri, item: harness.item)
        }
        XCTAssertTrue(harness.coordinator.selectedRenditions.isEmpty)
        XCTAssertEqual(harness.coordinator.invalidationCount, 0)
    }

    func testAudioOnlyDirectPlaylistPrebindsOnlyRendition() async throws {
        let rendition = AudioRenditionIdentity(rawValue: 2)
        let harness = try await Task21Harness(directAudioOnlyRendition: rendition)
        _ = try await harness.prepare()
        XCTAssertEqual(harness.coordinator.selectedRenditions, [rendition])
        XCTAssertEqual(harness.coordinator.selectionRevision, 1)
    }

    func testDirectAudioPreparationBindsServedPublicationAfterProducerAdvancesBeforeFirstGET() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2),
                startupPrefix: true, advanceBeforeInitialHTTP: true)
        } body: { harness in
            let initial = harness.initialPublicationSequence
            let prepared = try await harness.prepare()
            XCTAssertGreaterThan(prepared.identity.publicationSequence, initial)
            let selection = try XCTUnwrap(prepared.identity.audioSelectionCapability)
            XCTAssertEqual(selection.publicationSequence, prepared.identity.publicationSequence)
            XCTAssertEqual(selection.renditionIdentity, .init(rawValue: 2))
            XCTAssertNotNil(prepared.identity.timelineMappingAuthority.aacPrefixReceipt)
            XCTAssertFalse(prepared.coverageDependencies.isEmpty)
            XCTAssertTrue(prepared.coverageDependencies.allSatisfy {
                $0.initializationBodyCompleted && $0.mediaBodyCompleted
            })
            XCTAssertEqual(harness.driver.prerollCallCount, 1)
            XCTAssertEqual(harness.driver.audibleSelectionCallCount, 0)
            XCTAssertEqual(harness.coordinator.currentItemIdentity, prepared.item)
            XCTAssertEqual(harness.driver.emitAccessLogURI(harness.installedItemURL), .matching,
                           "The installed callback must classify the adopted publication and its selection")
            _ = try await harness.activate()
            XCTAssertEqual(harness.driver.playCallCount, 1)
        }
    }

    func testSourceAACDeclarationCannotBorrowEncodedAACTerminalProof() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2), declaredSourceAACWithEncodedBinding: true)
        } body: { harness in
            await XCTAssertThrowsErrorAsync(try await harness.prepare())
            XCTAssertEqual(harness.driver.playCallCount, 0)
            XCTAssertEqual(harness.driver.prerollCallCount, 0, "Missing authentic source binding must fail before SDK media waits")
        }
    }

    func testDirectPublicationAdoptionRequiresExactOwnerBindingsAndRemainsFrozen() async throws {
        let fixture = try await Task21HarnessAuthorityFixture.make(
            lifecycle: AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: 24_131),
            audioOnly: true, startupPrefix: true, advanceBeforeInitialHTTP: true)
        defer { fixture.shutdown() }
        let original = fixture.request
        let requirement = try XCTUnwrap(original.audioParticipants.first)
        for mutation in 0..<6 {
            let request = AVPlayerItemPreparationRequest(
                itemURL: mutation == 0 ? URL(string: "http://127.0.0.1:1/foreign.m3u8")! : original.itemURL,
                item: mutation == 1 ? Task21Fixtures.staleGenerationItem(from: original.item)
                    : mutation == 5 ? Task21Fixtures.staleLifecycleItem(from: original.item) : original.item,
                publicationSequence: original.publicationSequence,
                audioParticipants: [.init(renditionIdentity: requirement.renditionIdentity,
                    codec: requirement.codec,
                    terminalBinding: mutation == 3 ? nil : requirement.terminalBinding,
                    renditionBinding: mutation == 4 ? nil : requirement.renditionBinding)],
                directAudioOnlyRendition: mutation == 2 ? .init(rawValue: 999) : original.directAudioOnlyRendition)
            XCTAssertThrowsError(try fixture.server.completedDirectPreparationRequest(
                replacing: request, source: fixture.source)) {
                XCTAssertEqual($0 as? AVPlayerItemCoordinatorFailure, .staleIdentity)
            }
            XCTAssertFalse(fixture.source.preparationOwner.completionIsFrozen)
        }
        let dormant = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        XCTAssertThrowsError(try fixture.server.completedDirectPreparationRequest(
            replacing: original, source: dormant))
        let served = try XCTUnwrap(fixture.server.completedDirectPreparationRequest(
            replacing: original, source: fixture.source))
        XCTAssertGreaterThan(served.publicationSequence, original.publicationSequence)
        XCTAssertEqual(served.item, original.item)
        XCTAssertEqual(served.itemURL, original.itemURL)
        XCTAssertTrue(served.audioParticipants.first?.terminalBinding === requirement.terminalBinding)
        XCTAssertTrue(served.audioParticipants.first?.renditionBinding === requirement.renditionBinding)
        XCTAssertFalse(fixture.source.preparationOwner.completionIsFrozen,
                       "Initial metadata binding must not freeze future seek/coverage HTTP completions")
        XCTAssertNil(try fixture.server.completedDirectPreparationRequest(
            replacing: original, source: fixture.source), "A bound owner cannot adopt again")
        XCTAssertNil(fixture.source.preparationPublicationBasis(itemURL: original.itemURL,
            item: original.item, publicationSequence: original.publicationSequence))
        XCTAssertNotNil(fixture.source.preparationPublicationBasis(itemURL: served.itemURL,
            item: served.item, publicationSequence: served.publicationSequence))
        fixture.source.retirePreparation()
        XCTAssertThrowsError(try fixture.server.completedDirectPreparationRequest(
            replacing: original, source: fixture.source))
    }

    func testDirectPublicationCanAdoptIndependentNewVersionWhenOldSelectionHasNoInitialization() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2),
                startupPrefix: true, omitInitialInitializationBodies: true)
        } body: { harness in
            XCTAssertEqual(harness.coordinator.selectedRenditions, [.init(rawValue: 2)])
            let initial = harness.initialPublicationSequence
            let later = try await harness.advancePausedPrefixAndCompleteBodies()
            XCTAssertGreaterThan(later.sequence, initial)
            let prepared = try await harness.prepare()
            XCTAssertEqual(prepared.identity.publicationSequence, later.sequence)
            let selected = try XCTUnwrap(prepared.identity.audioSelectionCapability)
            XCTAssertEqual(selected.publicationSequence, later.sequence)
            XCTAssertEqual(selected.renditionIdentity, .init(rawValue: 2))
            XCTAssertTrue(prepared.coverageDependencies.allSatisfy {
                $0.initializationBodyCompleted && $0.mediaBodyCompleted
            })
            XCTAssertEqual(harness.driver.emitAccessLogURI(harness.installedItemURL), .matching)
        }
    }

    func testDirectPublicationAdvanceWithoutMediaCompletionCannotAdoptAndCancelsThroughRegistry() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2),
                completeMediaBodies: false, startupPrefix: true, advanceBeforeInitialHTTP: true)
        } body: { harness in
            let ticket = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.sourceTask)
            let operation = Task { try await harness.prepare() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while harness.driver.primeMediaCallCount == 0, ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertEqual(harness.driver.primeMediaCallCount, 1)
            XCTAssertEqual(harness.coordinator.phase, .preparing)
            XCTAssertTrue(harness.coordinator.selectedRenditions.isEmpty)
            XCTAssertEqual(harness.driver.prerollCallCount, 0)
            XCTAssertTrue(harness.graph.registry.requestCancel(ticket))
            _ = try? await operation.value
            let outcome = await harness.graph.registry.joinOutputBackendOperation(ticket)
            if case .canceled = outcome {} else { XCTFail("Binding wait must cancel with its Registry owner") }
            XCTAssertNotEqual(harness.coordinator.phase, .prepared)
            XCTAssertEqual(harness.driver.playCallCount, 0)
            XCTAssertEqual(harness.driver.currentItemIdentity, harness.item)
        }
    }

    func testDirectAudioPreparationOmitsAlternativesButRequiresCompletedHTTPAuthority() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            harness.driver.audibleSelectionFailure = .insufficientCoverage
            let prepared = try await harness.prepare()
            XCTAssertEqual(prepared.item, harness.item)
            XCTAssertEqual(harness.coordinator.selectedRenditions, [.init(rawValue: 2)])
            XCTAssertTrue(prepared.coverageDependencies.allSatisfy {
                $0.initializationBodyCompleted && $0.mediaBodyCompleted
            })
            XCTAssertFalse(prepared.coverageDependencies.isEmpty)
            XCTAssertEqual(harness.driver.audibleSelectionCallCount, 0)
            XCTAssertEqual(harness.driver.primeMediaCallCount, 1)
            XCTAssertEqual(harness.driver.rate, 0)
            XCTAssertEqual(harness.driver.playCallCount, 0)
        }
    }

    func testMasterAudioPreparationStillRequiresAlternativeSelectionBeforePriming() async throws {
        for missingGroup in [false, true] {
            try await withOwnedSelectionHarness { try await Task21Harness() } body: { harness in
                if missingGroup { harness.driver.audibleSelectionFailure = .insufficientCoverage }
                if missingGroup {
                    await XCTAssertThrowsErrorAsync(try await harness.prepare()) {
                        XCTAssertEqual($0 as? AVPlayerItemCoordinatorFailure, .insufficientCoverage)
                    }
                    XCTAssertNotEqual(harness.coordinator.phase, .prepared)
                    XCTAssertEqual(harness.driver.primeMediaCallCount, 0)
                } else {
                    _ = try await harness.prepare()
                    XCTAssertEqual(harness.driver.primeMediaCallCount, 1)
                }
                XCTAssertEqual(harness.driver.audibleSelectionCallCount, 1)
                XCTAssertEqual(harness.driver.playCallCount, 0)
            }
        }
    }

    func testForgedDirectFieldCannotAuthorizeGenuineMasterAVPublication() async throws {
        try await withOwnedSelectionHarness {
            try await Task21Harness(forgedDirectAudioOnlyRendition: .init(rawValue: 2))
        } body: { harness in
            await XCTAssertThrowsErrorAsync(try await harness.prepare()) {
                XCTAssertEqual($0 as? AVPlayerItemCoordinatorFailure, .insufficientCoverage)
            }
            XCTAssertNotEqual(harness.coordinator.phase, .prepared)
            XCTAssertEqual(harness.driver.playCallCount, 0)
        }
    }

    func testDirectAudioPreparationRejectsConflictingPublicationShapeAndRendition() async throws {
        for mutation in 0..<4 {
            try await withOwnedSelectionHarness {
                try await Task21Harness(
                    directAudioOnlyRendition: .init(rawValue: 2),
                    forgedDirectAudioOnlyRendition: mutation == 3 ? .init(rawValue: 999) : nil)
            } body: { harness in
                switch mutation {
                case 0: harness.evidence.masterPlaylistCompleted = true
                case 1: harness.evidence.videoParticipantCount = 1
                case 2: harness.evidence.completedRenditions.append(.init(rawValue: 202))
                default: break
                }
                await XCTAssertThrowsErrorAsync(try await harness.prepare())
                XCTAssertNotEqual(harness.coordinator.phase, .prepared)
                XCTAssertEqual(harness.driver.playCallCount, 0)
            }
        }
    }

    func testDirectAudioPreparationRejectsMissingHTTPBodyAndWrongPublicationIdentity() async throws {
        for mutation in [Task21FakeEvidenceSource.ReadinessIdentityMutation.none, .url, .generation, .sequence] {
            try await withOwnedSelectionHarness {
                try await Task21Harness(
                    directAudioOnlyRendition: .init(rawValue: 2),
                    completeMediaBodies: mutation != .none)
            } body: { harness in
                harness.evidence.readinessIdentityMutation = mutation
                await XCTAssertThrowsErrorAsync(try await harness.prepare()) {
                    XCTAssertEqual($0 as? AVPlayerItemCoordinatorFailure, .insufficientCoverage)
                }
                XCTAssertNotEqual(harness.coordinator.phase, .prepared)
                XCTAssertEqual(harness.driver.playCallCount, 0)
            }
        }
    }

    func testDirectAudioPreparationRejectsReplacedItemDuringPriming() async throws {
        for (changeLifecycle, advanceBeforeInitialHTTP) in [(false, false), (true, false), (false, true), (true, true)] {
            let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
            let owner: Task21OwnedTestHarness
            do {
                let harness = try await Task21Harness(directAudioOnlyRendition: .init(rawValue: 2),
                    startupPrefix: advanceBeforeInitialHTTP,
                    advanceBeforeInitialHTTP: advanceBeforeInitialHTTP)
                owner = Task21OwnedTestHarness(harness, resourceBaseline: resourceBaseline)
                addTeardownBlock {
                    try await owner.tearDownFailedTransport()
                    try await owner.tearDown()
                }
                let original = harness.item
                let replacement = changeLifecycle ? Task21Fixtures.staleLifecycleItem(from: original)
                    : Task21Fixtures.staleGenerationItem(from: original)
                harness.driver.onPrimeMediaData = { [weak driver = harness.driver] in
                    driver?.currentItemIdentity = replacement
                }
                await XCTAssertThrowsErrorAsync(try await harness.prepare()) {
                    XCTAssertEqual($0 as? AVPlayerItemCoordinatorFailure, .staleIdentity)
                }
                XCTAssertNotEqual(harness.coordinator.phase, .prepared)
                XCTAssertEqual(harness.driver.primeMediaCallCount, 1)
                XCTAssertEqual(harness.driver.playCallCount, 0)
                try await owner.tearDownFailedTransport()
                XCTAssertEqual(harness.driver.currentItemIdentity, replacement,
                    "Cleanup must preserve the replaced item instead of manufacturing an original-item proof")
                XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
                XCTAssertNil(harness.backend.quiescenceReceipt)
                XCTAssertNil(harness.backend.lastRetiredEpoch)
            }
            // The local alias is gone. Check weak owners and the original ledger
            // baseline before admitting the next fixture, without another proof.
            try await owner.tearDown()
        }
    }

    func testStaleItemLifecycleAndPrerollCompletionsCannotPrepare() async throws {
        for mutation in [Task21PrepareMutation.wrongLifecycle, .wrongItemGeneration, .stalePreroll] {
            let harness = try await Task21Harness(prepareMutation: mutation)
            await XCTAssertThrowsErrorAsync(try await harness.prepare(), "\(mutation)")
            XCTAssertNotEqual(harness.coordinator.phase, .prepared)
            try await harness.shutdown()
        }
    }

    func testActivationCallsPlayExactlyOnceOnlyForMatchingPermit() async throws {
        let harness = try await Task21Harness(diagnosticPhases: true)
        task21FixturePhase("harness.ready", enabled: true)
        _ = try await harness.prepare()
        task21FixturePhase("prepare.returned", enabled: true)
        let result = try await harness.activate()
        task21FixturePhase("activate.returned", enabled: true)
        XCTAssertEqual(result, .armed(harness.activation))
        XCTAssertEqual(harness.driver.playCallCount, 1)
        let duplicate = try await harness.activate()
        XCTAssertEqual(duplicate, .alreadyArmed(harness.activation))
        XCTAssertEqual(harness.driver.playCallCount, 1)
        let stale = try await harness.activate(stale: true)
        XCTAssertEqual(stale, .rejected)
    }

    func testLiveAVPreparationUsesWriterPrefixWhenFinalTailIsOutsidePublication() async throws {
        let harness = try await Task21Harness()
        try harness.assertLiveAVPrefixPrerequisites()
        let prepared = try await harness.prepare()
        XCTAssertNotNil(prepared.identity.timelineMappingAuthority.aacPrefixReceipt)
        XCTAssertNil(prepared.identity.timelineMappingAuthority.aacEndpointReceipt)
        XCTAssertNil(harness.driver.constrainedPlaybackEnd,
            "a live prefix must not invent the unpublished final endpoint")
        XCTAssertEqual(harness.driver.prerollCallCount, 1)
        try await harness.shutdown()
    }

    func testWaitingPlayingCyclesRemainOneAuthorizationAndPublishOnlyCurrentPlaying() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare(); _ = try await harness.activate()
        for _ in 0..<10_000 {
            harness.observe(.waitingToPlayAtSpecifiedRate); harness.observe(.playing)
        }
        XCTAssertEqual(harness.driver.playCallCount, 1)
        XCTAssertEqual(harness.coordinator.authorizationCount, 1)
        XCTAssertEqual(harness.coordinator.stopTaskCount, 0)
        XCTAssertEqual(harness.coordinator.lastPublishedTimeControlStatus, .playing)
    }

    func testSafetyCASBeforePlayingDropsPlayingAndUsesOneStopTask() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare(); _ = try await harness.activate()
        let stop = Task { try await harness.stop() }
        await harness.driver.waitForPauseCall()
        harness.observe(.playing)
        _ = try await stop.value
        XCTAssertEqual(harness.coordinator.publishedPlayingCount, 0)
        XCTAssertEqual(harness.coordinator.stopTaskCount, 1)
    }

    func testPlayingBeforeSafetyCASPublishesOnlyThenStopsOnce() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare(); _ = try await harness.activate()
        harness.observe(.playing)
        XCTAssertEqual(harness.coordinator.publishedPlayingCount, 1)
        _ = try await harness.stop()
        harness.observe(.playing)
        XCTAssertEqual(harness.coordinator.publishedPlayingCount, 1)
        XCTAssertEqual(harness.coordinator.stopTaskCount, 1)
    }

    func testRevocationWhilePlayQueuedPreventsPlayCall() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare()
        _ = try await harness.stop()
        let result = try await harness.activate()
        XCTAssertEqual(result, .rejected)
        XCTAssertEqual(harness.driver.playCallCount, 0)
    }

    func testRevocationWhilePlayRunningWaitsForTerminalBeforeStop() async throws {
        try await withConnectedPlayerLifecycleHarness { harness in
            _ = try await harness.prepare()
            harness.driver.holdPlayCompletion = true
            defer {
                harness.driver.releasePlayCompletion()
                harness.driver.holdAudioConnectionCompletion = false
                harness.driver.releaseAudioConnection()
            }
            let activation = Task { try await harness.activate() }
            await harness.driver.waitForPlayCall()
            let invocation = try XCTUnwrap(harness.driver.lastPositiveRateInvocation)
            harness.driver.holdAudioConnectionCompletion = true
            let stop = Task { try await harness.stop() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while harness.graph.registry.outputResourceContextSnapshot()?.suspend == nil,
                  ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertNotNil(harness.graph.registry.outputResourceContextSnapshot()?.suspend)
            guard !invocation.revalidateCurrentAuthority() else {
                throw AVPlayerItemCoordinatorFailure.operationInFlight
            }
            XCTAssertEqual(harness.driver.pauseCallCount, 0,
                           "Revocation must join the running positive-rate call before pausing")
            XCTAssertEqual(harness.backend.suspendCallCount, 0)
            harness.driver.releasePlayCompletion()
            let rollbackHeld = await harness.driver.waitForHeldAudioConnection()
            XCTAssertTrue(rollbackHeld, "The original activation must own its rollback disconnect")
            guard rollbackHeld else { throw AVPlayerItemCoordinatorFailure.operationInFlight }
            XCTAssertEqual(harness.driver.pauseCallCount, 1)
            XCTAssertEqual(harness.backend.suspendCallCount, 0,
                           "The signed stop must join activation rollback through its physical terminal")
            XCTAssertEqual(harness.coordinator.stopTaskCount, 0)
            XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
            harness.driver.holdAudioConnectionCompletion = false
            harness.driver.releaseAudioConnection()
            let activationResult = try await activation.value
            let receipt = try await stop.value
            XCTAssertEqual(activationResult, .rejected)
            XCTAssertEqual(harness.driver.pauseCallCount, 2,
                           "One activation rollback pause precedes the one signed stop pause")
            XCTAssertEqual(harness.backend.suspendCallCount, 1)
            XCTAssertEqual(harness.coordinator.stopTaskCount, 1)
            XCTAssertEqual(receipt.priorActivationEpoch, invocation.activation)
            XCTAssertTrue(harness.coordinator.accept(receipt))
            XCTAssertEqual(harness.driver.operations.suffix(5),
                           [.cancelPrerolls, .pause, .cancelPrerolls, .pause, .readPausedState])
        }
    }

    func testSuspendBeforeActivationUsesNilPriorAuthorizationButRunsFullStop() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare()
        let receipt = try await harness.stop()
        XCTAssertNil(receipt.priorActivationEpoch)
        XCTAssertEqual(harness.driver.operations, [.install, .seek, .preroll, .readPausedState,
                                                    .cancelPrerolls, .pause, .readPausedState])
    }

    func testSuspendIsSingleFlightAndOrdersCancelPrerollPauseRateZeroReplaceNilObserverRemoval() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare(); _ = try await harness.activate()
        async let first = harness.stop()
        async let second = harness.stop()
        let firstReceipt = try await first
        let secondReceipt = try await second
        XCTAssertEqual(firstReceipt, secondReceipt)
        XCTAssertEqual(harness.coordinator.stopTaskCount, 1)
        XCTAssertEqual(harness.driver.operations.suffix(3), [.cancelPrerolls, .pause, .readPausedState])
    }

    func testKVOOnlyWakesStopTaskAndCannotSignQuiescenceWithoutDirectPausedRead() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare(); _ = try await harness.activate()
        harness.driver.holdDirectPausedRead = true
        let stop = Task { try await harness.stop() }
        await harness.driver.waitForPauseCall()
        harness.observe(.paused)
        await Task.yield()
        XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
        harness.driver.releaseDirectPausedRead(rate: 0, status: .paused)
        _ = try await stop.value
        XCTAssertNotNil(harness.coordinator.lastQuiescenceReceipt)
    }

    func testStopWaitsForRateZeroAndCannotReplaceItemEarly() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare(); _ = try await harness.activate()
        harness.driver.holdDirectPausedRead = true
        let stop = Task { try await harness.stop() }
        await harness.driver.waitForPauseCall()
        XCTAssertFalse(harness.driver.operations.contains(.replaceNil))
        harness.driver.releaseDirectPausedRead(rate: 0, status: .paused)
        let receipt = try await stop.value
        try harness.coordinator.completeLifecycleCleanup(receipt)
        XCTAssertTrue(harness.driver.operations.contains(.replaceNil))
    }

    func testStrongerSuspendAfterQuiescenceUsesFreshStopNonceAndReceipt() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare()
        let first = try await harness.stop()
        try harness.reinstall()
        let second = try await harness.stop(strongerReason: true)
        XCTAssertNil(first.stopNonce)
        XCTAssertNil(second.stopNonce,
                     "未开放 potentially-audible interval 时 close claim 必须为 nil")
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(harness.coordinator.stopTaskCount, 2)
    }

    func testStaleKVOStopReceiptAndCancelCannotAffectReplacementItem() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare()
        _ = try await harness.activate()
        let revoked = try XCTUnwrap(harness.backend.lastActivationInvocation)
        let old = try await harness.stop()
        try harness.reinstall()
        harness.coordinator.observeTimeControlStatus(.playing, item: harness.oldItem,
                                                     activation: harness.activation)
        XCTAssertFalse(harness.coordinator.accept(old))
        let replacementPhase = harness.coordinator.phase
        XCTAssertFalse(revoked.requestAutomaticSuspend(item: harness.oldItem))
        XCTAssertFalse(revoked.requestAutomaticSuspend(item: harness.item),
                       "A retired activation cannot retarget cleanup to a replacement item")
        XCTAssertEqual(harness.coordinator.phase, replacementPhase)
        XCTAssertNil(harness.graph.registry.outputResourceContextSnapshot()?.suspend)
        harness.coordinator.cancel(item: harness.oldItem)
        XCTAssertEqual(harness.coordinator.currentItemIdentity, harness.item)
        XCTAssertEqual(harness.driver.pauseCallCount, 1)
    }

    func testSuspendTimeoutKeepsOriginalStopAliveAndNeverCreatesSecondPause() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare(); _ = try await harness.activate()
        harness.driver.holdDirectPausedRead = true
        let stop = Task { try await harness.stop() }
        await harness.driver.waitForPauseCall()
        harness.coordinator.timeoutCurrentStop()
        harness.coordinator.timeoutCurrentStop()
        XCTAssertEqual(harness.driver.pauseCallCount, 1)
        harness.driver.releaseDirectPausedRead(rate: 0, status: .paused)
        _ = try await stop.value
        XCTAssertEqual(harness.driver.pauseCallCount, 1)
    }

    func testQuiescenceReceiptMatchesLifecycleItemActivationStopNonceAndCloseClaim() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare(); _ = try await harness.activate()
        let receipt = try await harness.stop()
        XCTAssertTrue(receipt.matches(item: harness.oldItem, suspendTicket: harness.suspendTicket,
                                      priorActivationEpoch: harness.activation,
                                      closeClaim: harness.closeClaim))
        for mutation in Task21ReceiptMutation.allCases {
            XCTAssertFalse(mutation.apply(to: receipt).matches(item: harness.oldItem,
                suspendTicket: harness.suspendTicket, priorActivationEpoch: harness.activation,
                closeClaim: harness.closeClaim), "\(mutation)")
        }
    }

    func testCoordinatorNeverAppliesManualLatencyShift() async throws {
        let harness = try await Task21Harness()
        addTeardownBlock { try await harness.shutdown() }
        let prepared = try await harness.prepare()
        let authority = prepared.identity.timelineMappingAuthority
        let expectedMediaTime = try XCTUnwrap(
            try authority.mapping.latestBoundary(withLead: Task21Fixtures.time(3)))
        let expectedPlayerTime = try authority.playerItemTime(for: expectedMediaTime)
        XCTAssertNotEqual(expectedMediaTime, expectedPlayerTime,
            "The real fixture must exercise its nonzero media-to-player timeline offset")
        XCTAssertEqual(prepared.identity.mediaTime, expectedMediaTime)
        XCTAssertEqual(harness.driver.requestedSeekTime, expectedPlayerTime,
            "Seek must use the authenticated timeline mapping without an extra latency shift")
        XCTAssertEqual(harness.driver.manualLatencyShiftCallCount, 0)
    }

    func testRealAVPlayerLoopbackRequestsPlaylistInitMediaAndPreparesAtRateZero() async throws {
        let fixture = try await Task21RealIntegrationFixture.make(startupPrefix: true)
        let owner = Task21RealIntegrationFixture.Owner(fixture)
        addTeardownBlock { try await owner.tearDown() }
        try fixture.assertStartupPrefixPublication()
        let prepared = try await fixture.prepare()
        let physical = try XCTUnwrap(fixture.player.currentItem)
        let group = try await fixture.audibleGroupForAssertion(physical)
        XCTAssertNil(group, "Native direct audio must prepare without an alternative selection group")
        XCTAssertFalse(fixture.hasVideoParticipant)
        XCTAssertEqual(fixture.player.rate, 0)
        XCTAssertTrue(prepared.coverageDependencies.contains { $0.initializationBodyCompleted })
        XCTAssertTrue(prepared.coverageDependencies.contains { $0.mediaBodyCompleted })
        XCTAssertGreaterThan(fixture.completedBodyRequestCount, 0)
        XCTAssertGreaterThan(fixture.acceptedGETs.playlistCount, 0)
        XCTAssertGreaterThan(fixture.acceptedGETs.initializationCount, 0)
        XCTAssertGreaterThan(fixture.acceptedGETs.mediaCount, 0)
    }

    func testTVOS27NativeMasterAVPreparationRetainsAlternativeSelection() async throws {
        let fixture = try await Task21RealIntegrationFixture.make(includeVideo: true, startupPrefix: true)
        let owner = Task21RealIntegrationFixture.Owner(fixture)
        addTeardownBlock { try await owner.tearDown() }
        try fixture.assertStartupPrefixPublication()
        let prepared = try await fixture.prepare()
        let physical = try XCTUnwrap(fixture.player.currentItem)
        let group = try await fixture.audibleGroupForAssertion(physical)
        XCTAssertNotNil(group)
        XCTAssertTrue(fixture.hasVideoParticipant)
        XCTAssertFalse(prepared.coverageDependencies.isEmpty)
        XCTAssertEqual(fixture.player.rate, 0)
    }

    func testPositiveRateAdmissionConsumesRegistryActivationCapabilityAndRevalidatesAfterPlayReturn() async throws {
        let forged = try await Task21Harness()
        _ = try await forged.prepare()
        let forgedResult = try await forged.activate(stale: true)
        XCTAssertEqual(forgedResult, .rejected,
                       "调用方自构造的 authorization 不能取得正 rate 权限")
        XCTAssertEqual(forged.driver.playCallCount, 0)
        try await forged.shutdown()

        let invalidated = try await Task21Harness()
        _ = try await invalidated.prepare()
        invalidated.driver.holdPlayCompletion = true
        let activation = Task {
            try await invalidated.activate()
        }
        await invalidated.driver.waitForPlayCall()
        invalidated.evidence.completedRenditions.append(.init(rawValue: 202))
        invalidated.driver.releasePlayCompletion()
        let invalidatedResult = try await activation.value
        XCTAssertEqual(invalidatedResult, .rejected,
                       "play 返回后必须重新核验失效状态")
        try await invalidated.shutdown()
    }

    func testResponseTerminalCapabilityAloneBindsRenditionAndConflictClosesReadinessBeforeStop() async throws {
        let premature = try await Task21Harness(completeMediaBodies: false)
        XCTAssertTrue(premature.coordinator.selectedRenditions.isEmpty,
                      "裸 ingress 不能替代 Task20 全 body send terminal capability")
        try await premature.shutdown()

        let active = try await Task21Harness()
        _ = try await active.prepare()
        _ = try await active.activate()
        active.evidence.completedRenditions.append(.init(rawValue: 202))
        for _ in 0..<4 { await Task.yield() }
        XCTAssertEqual(active.coordinator.phase, .stopping,
                       "正 rate 后的 rendition 冲突必须进入同一 stop 链")
        XCTAssertEqual(active.coordinator.stopTaskCount, 1,
                       "真实 terminal 冲突必须投递唯一 Registry stop/reprepare 请求")
        try await active.shutdown()
    }

    func testReadinessRejectsCrossServerEvidenceAndRequiresFrozenAVParticipantsAndCompletedBodies() async throws {
        let unboundEvidence = try await Task21Harness(prepareMutation: .missingRendition)
        await XCTAssertThrowsErrorAsync(try await unboundEvidence.prepare())
        XCTAssertEqual(unboundEvidence.driver.prerollCallCount, 0,
                       "没有同一 loopback publication/server capability 时不得 ready")
        try await unboundEvidence.shutdown()

        for mutation in [Task21PrepareMutation.headOnly, .incompleteBody, .wrongDigest,
                         .wrongItemGeneration] {
            let harness = try await Task21Harness(prepareMutation: mutation)
            await XCTAssertThrowsErrorAsync(try await harness.prepare(), "\(mutation)")
            XCTAssertEqual(harness.driver.playCallCount, 0)
            try await harness.shutdown()
        }
    }

    func testFiniteAVPublicationRetainsAcceptedTerminalTailsBeforeNativePlayback() async throws {
        let fixture = try await Task21RealIntegrationFixture.make(endList: true, includeVideo: true)
        let owner = Task21RealIntegrationFixture.Owner(fixture)
        addTeardownBlock { try await owner.tearDown() }
        try fixture.assertFiniteAVPublication()
    }

    func testRealAVMasterSelectedAudioAndVideoShareThreeSecondCompletedBodyCoverage() async throws {
        let fixture = try await Task21RealIntegrationFixture.make(includeVideo: true, startupPrefix: true)
        let owner = Task21RealIntegrationFixture.Owner(fixture)
        addTeardownBlock { try await owner.tearDown() }
        try fixture.assertStartupPrefixPublication()
        _ = try await fixture.prepare()
        XCTAssertTrue(fixture.hasVideoParticipant,
                      "本 selector 必须经过真实 master、video 与 selected audio participant")
        XCTAssertGreaterThan(fixture.acceptedGETs.playlistCount, 1)
        XCTAssertGreaterThan(fixture.acceptedGETs.initializationCount, 1)
        XCTAssertGreaterThan(fixture.acceptedGETs.mediaCount, 1)
    }

    func testStopRequiresRegistrySuspendClaimAndDoesNotJoinDifferentParameters() async throws {
        try await withConnectedPlayerLifecycleHarness { neverActivated in
            _ = try await neverActivated.prepare()
            let inactiveReceipt = try await neverActivated.stop()
            XCTAssertNil(inactiveReceipt.closeClaim,
                         "未开放 interval 时 Registry 签发的 close claim 必须为 nil")
        }

        try await withConnectedPlayerLifecycleHarness { active in
            _ = try await active.prepare()
            _ = try await active.activate()
            active.driver.holdDirectPausedRead = true
            let first = Task { try await active.stop() }
            defer {
                active.driver.releaseDirectPausedRead(rate: 0, status: .paused)
                first.cancel()
            }
            let paused = await active.driver.waitForPauseCall(timeout: .seconds(2))
            XCTAssertTrue(paused, "The first owned suspend must reach its physical pause")
            let second = Task { try await active.stop(strongerReason: true) }
            defer { second.cancel() }
            active.driver.releaseDirectPausedRead(rate: 0, status: .paused)
            _ = try await first.value
            await XCTAssertThrowsErrorAsync(try await second.value,
                                            "不同参数不能收到首个 stop task 的 receipt")
        }
    }

    func testQuiescenceReceiptRemainsVerifiableAfterCleanupAndDirectStateMatchesInstalledItem() async throws {
        func checkpoint(_ stage: String) {
            print("TASK21_QUIESCENCE_CHECKPOINT stage=\(stage) "
                + "resourceBytes=\(PlaybackResourceContextLedger.shared.chargedBytes) "
                + "history=\(PlaybackDiagnosticTracker.shared.current)")
        }
        do {
            checkpoint("completed.construct.begin")
            let completed = try await Task21Harness()
            checkpoint("completed.construct.end")
            checkpoint("completed.prepare.begin")
            _ = try await completed.prepare()
            checkpoint("completed.prepare.end")
            checkpoint("completed.activate.begin")
            _ = try await completed.activate()
            checkpoint("completed.activate.end")
            checkpoint("completed.stop.begin")
            let receipt = try await completed.stop()
            checkpoint("completed.stop.end")
            try completed.coordinator.completeLifecycleCleanup(receipt)
            XCTAssertNil(completed.driver.currentItemIdentity)
            XCTAssertEqual(completed.coordinator.phase, .quiescent)
            XCTAssertTrue(completed.coordinator.accept(receipt),
                          "request 清空后仍必须验收已签发的完整 receipt")
            let invocation = try XCTUnwrap(completed.backend.lastSuspendInvocation)
            checkpoint("completed.replay.begin")
            let joined = try await completed.coordinator.stop(invocation)
            checkpoint("completed.replay.end")
            XCTAssertTrue(joined.identity === receipt.identity,
                          "清理后同票必须领取原 receipt identity")
            XCTAssertEqual(joined, receipt)
            checkpoint("completed.shutdown.begin")
            try await completed.shutdown()
            checkpoint("completed.shutdown.end")
            XCTAssertTrue(completed.backend.quiescenceReceipt?.identity === receipt.identity,
                          "terminal retirement must preserve the original successful stop receipt")
            XCTAssertNotEqual(completed.backend.lastSuspendInvocation?.suspendTicket,
                              invocation.suspendTicket,
                              "terminal cleanup must exercise the Registry's replacement suspend ticket")
            XCTAssertEqual(completed.backend.lastRetiredEpoch, completed.lifecycle)

            checkpoint("foreign.construct.begin")
            let foreign = try await Task21Harness()
            checkpoint("foreign.construct.end")
            checkpoint("foreign.prepare.begin")
            _ = try await foreign.prepare()
            checkpoint("foreign.prepare.end")
            checkpoint("foreign.activate.begin")
            _ = try await foreign.activate()
            checkpoint("foreign.activate.end")
            checkpoint("foreign.stop.begin")
            _ = try await foreign.stop()
            checkpoint("foreign.stop.end")
            let foreignInvocation = try XCTUnwrap(foreign.backend.lastSuspendInvocation)
            await XCTAssertThrowsErrorAsync(try await completed.coordinator.stop(foreignInvocation),
                "独立 Registry 复用数值 nonce 的外来票也不能领取旧 receipt")
            checkpoint("foreign.shutdown.begin")
            try await foreign.shutdown()
            checkpoint("foreign.shutdown.end")
        }
        do {
            checkpoint("retired.construct.begin")
            let retired = try await Task21Harness()
            checkpoint("retired.construct.end")
            checkpoint("retired.prepare.begin")
            _ = try await retired.prepare()
            checkpoint("retired.prepare.end")
            checkpoint("retired.activate.begin")
            _ = try await retired.activate()
            checkpoint("retired.activate.end")
            checkpoint("retired.stop.begin")
            let retiredReceipt = try await retired.stop()
            checkpoint("retired.stop.end")
            let retiredInvocation = try XCTUnwrap(retired.backend.lastSuspendInvocation)
            retired.evidence.completedRenditions.append(.init(rawValue: 202))
            for _ in 0..<32 { await Task.yield() }
            checkpoint("retired.replacement.begin")
            try await retired.coordinator.retireForReplacement(retired.item.outputLifecycleEpoch)
            checkpoint("retired.replacement.end")
            XCTAssertNil(retired.driver.currentItemIdentity)
            checkpoint("retired.replay.begin")
            let retiredJoin = try await retired.coordinator.stop(retiredInvocation)
            checkpoint("retired.replay.end")
            XCTAssertTrue(retiredJoin.identity === retiredReceipt.identity,
                          "replacement retirement 清 request 后也须 join 原停止终态")
            XCTAssertEqual(retiredJoin, retiredReceipt)
            checkpoint("retired.shutdown.begin")
            try await retired.shutdown()
            checkpoint("retired.shutdown.end")
        }
        checkpoint("mismatched.construct.begin")
        let mismatched = try await Task21Harness()
        checkpoint("mismatched.construct.end")
        checkpoint("mismatched.prepare.begin")
        _ = try await mismatched.prepare()
        checkpoint("mismatched.prepare.end")
        checkpoint("mismatched.activate.begin")
        _ = try await mismatched.activate()
        checkpoint("mismatched.activate.end")
        mismatched.driver.currentItemIdentity = Task21Fixtures.staleGenerationItem(from: mismatched.item)
        let corruptedIdentity = mismatched.driver.currentItemIdentity
        let failedStop = Task { try await mismatched.stop() }
        defer {
            mismatched.backend.allowRetirementCompletion()
            failedStop.cancel()
        }
        checkpoint("mismatched.retirement_arrival.begin")
        let retirementArrived = await mismatched.backend.waitForRetirementCall(timeout: .seconds(2))
        checkpoint("mismatched.retirement_arrival.end")
        XCTAssertTrue(retirementArrived,
                      "The original failed Registry suspend must enter its genuine retirement call")
        // The Registry runner joins retirement before completing the failed stop.
        // Release only this fixture's completion gate before joining that runner;
        // the receipt/identity checks still force unconfirmed physical retirement.
        // Release on a failed arrival assertion too, so it cannot strand the task.
        mismatched.backend.allowRetirementCompletion()
        checkpoint("mismatched.stop.begin")
        await XCTAssertThrowsErrorAsync(try await failedStop.value,
                                        "direct state 必须来自实际 current item")
        checkpoint("mismatched.stop.end")
        XCTAssertEqual(mismatched.backend.lastError as? AVPlayerItemCoordinatorFailure,
                       .staleIdentity)
        XCTAssertNil(mismatched.backend.lastRetiredEpoch,
                     "Releasing a test gate must never confirm retirement of the corrupted item")
        XCTAssertNil(mismatched.backend.quiescenceReceipt)
        checkpoint("mismatched.transport_retire.begin")
        try await mismatched.retireFailedTestTransport()
        checkpoint("mismatched.transport_retire.end")
        XCTAssertEqual(mismatched.driver.currentItemIdentity, corruptedIdentity,
                       "cleanup must not restore the injected identity to manufacture quiescence")
        XCTAssertNil(mismatched.coordinator.lastQuiescenceReceipt)
        XCTAssertNil(mismatched.backend.quiescenceReceipt)
    }

    func testInstallPrepareAndStopTicketsAreSingleFlightAcrossAwaitCancellationAndTimeout() async throws {
        var checkpoint = "prepare.construct"
        defer {
            if checkpoint != "complete" {
                print("TASK21_SINGLEFLIGHT_FAILURE checkpoint=\(checkpoint) "
                    + "history=\(PlaybackDiagnosticTracker.shared.recentHistory)")
            }
        }
        let prepare = try await Task21Harness()
        checkpoint = "prepare.first"
        let first = try await prepare.prepare()
        checkpoint = "prepare.replay"
        let second = try await prepare.prepare()
        XCTAssertEqual(first.identity, second.identity,
                       "同一 item 的 prepare 必须加入原 operation ticket")
        checkpoint = "prepare.shutdown"
        try await prepare.shutdown()

        checkpoint = "stop.construct"
        let stop = try await Task21Harness()
        checkpoint = "stop.prepare"
        _ = try await stop.prepare()
        checkpoint = "stop.activate"
        _ = try await stop.activate()
        stop.driver.holdDirectPausedRead = true
        let pending = Task { try await stop.stop() }
        await stop.driver.waitForPauseCall()
        checkpoint = "stop.reinstall"
        XCTAssertThrowsError(try stop.reinstall())
        XCTAssertEqual(stop.coordinator.currentItemIdentity, stop.oldItem,
                       "install 不得清掉或越过在途 stop")
        stop.coordinator.timeoutCurrentStop()
        stop.driver.releaseDirectPausedRead(rate: 0, status: .paused)
        checkpoint = "stop.join"
        _ = try? await pending.value
        XCTAssertEqual(stop.driver.pauseCallCount, 1)
        checkpoint = "stop.shutdown"
        try await stop.shutdown()
        checkpoint = "complete"
    }

    func testPrerollCompletionRechecksSameIdentityRateZeroAndNonPlayingState() async throws {
        let harness = try await Task21Harness()
        harness.driver.stateAfterPreroll = .init(
            item: harness.item, rate: 1, timeControlStatus: .playing
        )
        await XCTAssertThrowsErrorAsync(try await harness.prepare())
        XCTAssertNotEqual(harness.coordinator.phase, .prepared)
    }

    func testRegisteredSuspendTaskOnlyStopsAndLifecycleCleanupOwnerDetachesItem() async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare()
        _ = try await harness.activate()
        _ = try await harness.stop()
        XCTAssertFalse(harness.driver.operations.contains(.replaceNil),
                       "stop subtask 不拥有 lifecycle detach")
        XCTAssertFalse(harness.driver.operations.contains(.removeObservers),
                       "KVO 只能由 quiescence 后的 cleanup owner 移除")
    }

    func testRegistryCapabilityIsConsumedOnceAtMainActorPlayBoundaryAndRevalidatedForPlayingRelay()
        async throws {
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let revokedOwner: Task21OwnedTestHarness
        do {
            let harness = try await Task21Harness()
            revokedOwner = Task21OwnedTestHarness(harness, resourceBaseline: resourceBaseline)
            addTeardownBlock { try await revokedOwner.tearDown() }
            _ = try await harness.prepare()
            harness.driver.beforePositiveRateSideEffect = { [weak harness] invocation in
                guard let harness,
                      let sourceTask = invocation.currentSnapshot?.sourceTask else { return }
                _ = harness.graph.registry.requestCancel(sourceTask)
            }

            let result = try await harness.activate()
            XCTAssertEqual(result, .rejected,
                           "正 rate 副作用紧邻边界必须再次消费 Registry 单次能力")
            XCTAssertEqual(harness.driver.playCallCount, 0)
            harness.driver.beforePositiveRateSideEffect = nil
        }
        // Drop this test's aliases before the owner joins the original Registry
        // runner and verifies exact ledger recovery, then build the next fixture.
        try await revokedOwner.tearDown()

        let playingOwner: Task21OwnedTestHarness
        do {
            let playing = try await Task21Harness()
            playingOwner = Task21OwnedTestHarness(playing, resourceBaseline: resourceBaseline)
            addTeardownBlock { try await playingOwner.tearDown() }
            _ = try await playing.prepare()
            _ = try await playing.activate()
            _ = playing.graph.registry.requestCancel(
                try XCTUnwrap(playing.graph.registry.outputResourceContextSnapshot()?.sourceTask)
            )
            playing.observe(.playing)
            XCTAssertEqual(playing.coordinator.publishedPlayingCount, 0,
                           "playing relay 发布前也必须重新核验同一 Registry 权威")
        }
        try await playingOwner.tearDown()
    }

    func testBackendQuiescenceProofClosesRegistryIntervalOnlyForExactDirectPausedIdentity()
        async throws {
        let harness = try await Task21Harness()
        _ = try await harness.prepare()
        _ = try await harness.activate()
        harness.driver.directStateOverride = AVPlayerDirectState(
            item: Task21Fixtures.staleGenerationItem(from: harness.item),
            rate: 0,
            timeControlStatus: .paused
        )

        let failedStop = Task { try await harness.stop() }
        defer {
            harness.backend.allowRetirementCompletion()
            failedStop.cancel()
        }
        let retirementArrived = await harness.backend.waitForRetirementCall(timeout: .seconds(2))
        XCTAssertTrue(retirementArrived,
                      "The genuine Registry failed-stop runner must reach retirement before its test gate opens")
        harness.backend.allowRetirementCompletion()
        await XCTAssertThrowsErrorAsync(try await failedStop.value)
        XCTAssertEqual(harness.backend.lastError as? AVPlayerItemCoordinatorFailure,
                       .directPauseNotConfirmed)
        XCTAssertNil(harness.backend.quiescenceReceipt)
        XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
        XCTAssertNil(harness.backend.lastRetiredEpoch)
        XCTAssertNotNil(harness.graph.registry.outputResourceContextSnapshot()?.interval,
                        "backend-kind proof 身份不匹配时 Registry 不得关闭 interval")
        try await harness.retireFailedTestTransport()
        XCTAssertNotNil(harness.graph.registry.outputResourceContextSnapshot()?.interval)
        XCTAssertEqual(harness.driver.directStateOverride?.item,
                       Task21Fixtures.staleGenerationItem(from: harness.item),
                       "Transport cleanup must not repair the injected state to manufacture a proof")
    }

    func testPositiveRateCapabilityAtomicallyRevalidatesConsumesAndPerformsMainActorPlay()
        async throws {
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let harness = try await Task21Harness()
        let owner = Task21OwnedTestHarness(harness, resourceBaseline: resourceBaseline)
        addTeardownBlock { try await owner.tearDown() }
        _ = try await harness.prepare()
        harness.driver.afterPositiveRateCapabilityConsumeBeforeSideEffect = { [weak harness] invocation in
            guard let harness, let sourceTask = invocation.currentSnapshot?.sourceTask else { return }
            _ = harness.graph.registry.requestCancel(sourceTask)
        }
        defer { harness.driver.afterPositiveRateCapabilityConsumeBeforeSideEffect = nil }

        let result = try await harness.activate()

        XCTAssertEqual(result, .rejected)
        XCTAssertEqual(harness.driver.playCallCount, 0,
                       "撤权不能插入 capability consume 与真实正 rate 副作用之间")
        XCTAssertEqual(harness.driver.rate, 0)
    }

    func testPlayingRelayRejectsAuthorityRevokedAfterPlayReturns() async throws {
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let harness = try await Task21Harness()
        let owner = Task21OwnedTestHarness(harness, resourceBaseline: resourceBaseline)
        addTeardownBlock { try await owner.tearDown() }
        _ = try await harness.prepare()
        _ = try await harness.activate()
        let source = try XCTUnwrap(
            harness.graph.registry.outputResourceContextSnapshot()?.sourceTask)
        let invocation = try XCTUnwrap(harness.backend.lastActivationInvocation)
        XCTAssertTrue(harness.graph.registry.requestCancel(source))
        XCTAssertFalse(invocation.revalidateCurrentAuthority())
        let priorSuspend = harness.graph.registry.outputResourceContextSnapshot()?.suspend
        XCTAssertFalse(invocation.requestAutomaticSuspend(
            item: Task21Fixtures.staleGenerationItem(from: harness.item)),
            "A mismatched item cannot use the retained activation's cleanup authority")
        XCTAssertEqual(harness.graph.registry.outputResourceContextSnapshot()?.suspend, priorSuspend)
        harness.driver.holdAudioConnectionCompletion = true
        defer {
            harness.driver.holdAudioConnectionCompletion = false
            harness.driver.releaseAudioConnection()
        }

        harness.driver.emitTimeControlStatus(.playing)

        // The callback is synchronous. No scheduler yield can stand in for
        // the immediate fence, or for joining the separate physical stop.
        XCTAssertEqual(harness.coordinator.publishedPlayingCount, 0)
        XCTAssertEqual(harness.coordinator.phase, .stopping,
                       "playing relay 发现权威已撤销后必须失败闭合")
        XCTAssertEqual(harness.driver.pauseCallCount, 0,
                       "The relay must not perform an unowned physical pause")
        XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
        let suspend = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.suspend,
                        "撤权后的 playing 不得仅静默丢弃，必须进入共享单飞 stop")
        let stopOwner = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.owner)
        XCTAssertEqual(stopOwner.reason, .pause)
        XCTAssertEqual(suspend.priorActivation, invocation.activation)
        harness.driver.emitTimeControlStatus(.playing)
        XCTAssertTrue(invocation.requestAutomaticSuspend(item: harness.item))
        XCTAssertEqual(harness.graph.registry.outputResourceContextSnapshot()?.owner, stopOwner)
        XCTAssertEqual(harness.graph.registry.outputResourceContextSnapshot()?.suspend, suspend)
        let disconnectHeld = await harness.driver.waitForHeldAudioConnection()
        XCTAssertTrue(disconnectHeld, "The original registered stop must reach physical disconnect")
        guard disconnectHeld else { throw AVPlayerItemCoordinatorFailure.operationInFlight }
        XCTAssertEqual(harness.driver.pauseCallCount, 1)
        XCTAssertEqual(harness.backend.suspendCallCount, 1)
        XCTAssertNil(harness.coordinator.lastQuiescenceReceipt,
                     "A pending disconnect cannot produce a quiescence receipt")
        XCTAssertNotNil(harness.graph.registry.outputResourceContextSnapshot()?.interval)
        harness.driver.holdAudioConnectionCompletion = false
        harness.driver.releaseAudioConnection()
        let stopped = await harness.graph.registry.joinOutputBackendOperation(suspend.task)
        guard case .succeeded = stopped else {
            XCTFail("The original revoked-activation stop did not complete: \(stopped)")
            return
        }
        let receipt = try XCTUnwrap(harness.backend.quiescenceReceipt)
        XCTAssertEqual(receipt.suspendTicket, suspend)
        XCTAssertTrue(harness.coordinator.accept(receipt))
        XCTAssertNil(harness.graph.registry.outputResourceContextSnapshot()?.interval)
        XCTAssertEqual(harness.driver.rate, 0)
        XCTAssertTrue(harness.driver.disconnectedFromSystemAudio)
        XCTAssertEqual(harness.coordinator.stopTaskCount, 1)
        XCTAssertEqual(harness.coordinator.invalidationCount, 0)
        XCTAssertEqual(harness.driver.playCallCount, 1)
        XCTAssertEqual(harness.driver.installCount, 1)
        XCTAssertEqual(harness.backend.retireCallCount, 0,
                       "Revoked playing must not start publication replacement")
    }

    func testRevokedPlayingArmsOwnedSuspendDeadlineBeforeHeldDisconnectCompletes() async throws {
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let clock = ManualPlaybackClock(100)
        let harness = try await Task21Harness(progressClock: clock, ownsProgressTerminalCleanup: true)
        let owner = Task21OwnedTestHarness(harness, resourceBaseline: resourceBaseline)
        addTeardownBlock { try await owner.tearDown() }
        _ = try await harness.prepare()
        _ = try await harness.activate()
        let scheduler = try XCTUnwrap(harness.progressScheduler)
        XCTAssertNotNil(scheduler.hlsProgressIdentitySnapshot())
        let handlerCount = clock.deadlineTimerHandlerInstallationCount
        let source = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(harness.graph.registry.requestCancel(source))
        harness.driver.holdAudioConnectionCompletion = true
        defer {
            harness.driver.holdAudioConnectionCompletion = false
            harness.driver.releaseAudioConnection()
            harness.backend.allowRetirementCompletion()
        }

        harness.driver.emitTimeControlStatus(.playing)

        let suspend = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot()?.suspend)
        let deadline = suspend.anchorInstant + 1_000_000_000
        XCTAssertEqual(harness.coordinator.phase, .stopping)
        XCTAssertNil(scheduler.hlsProgressIdentitySnapshot())
        XCTAssertEqual(scheduler.suspendTicketSnapshot(), suspend,
                       "The exact stop deadline must be armed before its async runner can return")
        XCTAssertEqual(scheduler.suspendNotAfterInstantSnapshot(), deadline)
        XCTAssertFalse(harness.graph.registry.executor.safetyIngress.snapshot.outputPermitPresent)
        XCTAssertFalse(harness.graph.registry.executor.safetyIngress.snapshot.readinessOpen)
        XCTAssertEqual(clock.deadlineTimerHandlerInstallationCount, handlerCount)
        let disconnectHeld = await harness.driver.waitForHeldAudioConnection()
        XCTAssertTrue(disconnectHeld)
        guard disconnectHeld else { throw AVPlayerItemCoordinatorFailure.operationInFlight }
        XCTAssertEqual(harness.backend.suspendCallCount, 1)
        XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)

        clock.set(nowNanoseconds: deadline - 1)
        harness.graph.registry.executor.sync {}
        XCTAssertFalse(harness.graph.registry.outputResourceContextSnapshot()?.suspendTimedOut == true)
        clock.advance(nanoseconds: 1)
        harness.graph.registry.executor.sync {}
        let timedOut = try XCTUnwrap(harness.graph.registry.outputResourceContextSnapshot())
        XCTAssertTrue(timedOut.suspendTimedOut,
                      "Timeout must execute while the original physical disconnect is still held")
        XCTAssertTrue(timedOut.poisoned)
        XCTAssertEqual(timedOut.suspend, suspend)
        XCTAssertNotNil(timedOut.interval,
                        "Timeout cannot manufacture physical quiescence or close the original interval")
        XCTAssertNil(harness.coordinator.lastQuiescenceReceipt)
        XCTAssertEqual(harness.driver.pauseCallCount, 1)
        XCTAssertEqual(harness.backend.retireCallCount, 0)
        XCTAssertNil(scheduler.suspendTicketSnapshot())
        let firstFailure = harness.graph.registry.playbackStateSnapshot()
        guard case .failed = firstFailure else {
            XCTFail("The original suspend deadline must publish its terminal failure")
            return
        }

        harness.driver.holdAudioConnectionCompletion = false
        harness.driver.releaseAudioConnection()
        harness.backend.allowRetirementCompletion()
        try await harness.joinProgressTerminalCleanup()
        XCTAssertEqual(harness.graph.registry.playbackStateSnapshot(), firstFailure)
        XCTAssertNil(harness.graph.registry.outputResourceContextSnapshot())
        XCTAssertNil(harness.driver.currentItemIdentity)
        XCTAssertTrue(harness.driver.disconnectedFromSystemAudio)
        XCTAssertEqual(harness.driver.playCallCount, 1)
        XCTAssertEqual(harness.backend.suspendCallCount, 1)
        XCTAssertEqual(harness.backend.retireCallCount, 1)
    }

    func testBackendQuiescenceReceiptRequiresExactPrivateIssuerIdentityAndSingleConsumption()
        async throws {
        let resourceBaseline = PlaybackResourceContextLedger.shared.chargedBytes
        let forgedOwner: Task21OwnedTestHarness
        do {
            let forged = try await Task21Harness()
            forgedOwner = Task21OwnedTestHarness(forged, resourceBaseline: resourceBaseline)
            addTeardownBlock { try await forgedOwner.tearDownCallerForgedTransport() }
            _ = try await forged.prepare()
            _ = try await forged.activate()
            forged.backend.returnCallerForgedQuiescence = true

            let rejectedStop = Task { try await forged.stop() }
            defer {
                forged.backend.allowRetirementCompletion()
                rejectedStop.cancel()
            }
            let arrived = await forged.backend.waitForRetirementCall(timeout: .seconds(2))
            XCTAssertTrue(arrived,
                          "The original rejected stop must reach retirement before its test gate opens")
            forged.backend.allowRetirementCompletion()
            await XCTAssertThrowsErrorAsync(try await rejectedStop.value,
                "普通 backend 不能用调用方布尔与公开 invocation 伪造 issuer receipt")
            XCTAssertNotNil(forged.graph.registry.outputResourceContextSnapshot()?.interval)
            XCTAssertNil(forged.backend.lastProof)
            XCTAssertNil(forged.backend.quiescenceReceipt)
            XCTAssertNil(forged.coordinator.lastQuiescenceReceipt)
            XCTAssertNil(forged.backend.lastRetiredEpoch)
            XCTAssertTrue(forged.backend.returnCallerForgedQuiescence)
        }
        try await forgedOwner.tearDownCallerForgedTransport()

        let replayOwner: Task21OwnedTestHarness
        do {
            let replay = try await Task21Harness()
            replayOwner = Task21OwnedTestHarness(replay, resourceBaseline: resourceBaseline)
            addTeardownBlock { try await replayOwner.tearDown() }
            _ = try await replay.prepare()
            _ = try await replay.activate()
            let receipt = try await replay.stop()
            XCTAssertFalse(replay.graph.registry.completeOutputSuspend(
                .quiescent(replay.backend.lastProof!),
                invocation: replay.backend.lastSuspendInvocation!,
                backend: replay.backend),
                "backend-kind opaque receipt 必须只能消费一次")
            XCTAssertTrue(replay.coordinator.accept(receipt))
        }
        try await replayOwner.tearDown()
    }

    func testNativeTrackWaitSlotRetainsBothObserversUntilCancellationRetiresToken() async throws {
        let slot = AVPlayerPrepareWaitSlot()
        let token = try slot.begin(.nativeTracks)
        let probe = NativeTrackWaitKVOProbe()
        let tracksCallbacks = NativeTrackWaitCallbackCount()
        let statusCallbacks = NativeTrackWaitCallbackCount()
        weak var tracksObservation: NSKeyValueObservation?
        weak var statusObservation: NSKeyValueObservation?
        // This object tests KVO ownership only; it supplies no media-format proof.
        autoreleasepool {
            let tracks = probe.observe(\.value) { _, _ in tracksCallbacks.record() }
            let status = probe.observe(\.value) { _, _ in statusCallbacks.record() }
            tracksObservation = tracks
            statusObservation = status
            slot.retain(tracks, token: token)
            slot.retainStatus(status, token: token)
        }
        XCTAssertNotNil(tracksObservation)
        XCTAssertNotNil(statusObservation)
        probe.value = 1
        XCTAssertEqual(tracksCallbacks.value, 1)
        XCTAssertEqual(statusCallbacks.value, 1)
        slot.cancelCurrent()
        XCTAssertEqual(slot.activePhase, .nativeTracks)
        XCTAssertNotNil(tracksObservation, "Logical cancellation cannot erase the physical KVO owner")
        XCTAssertNotNil(statusObservation)
        do {
            _ = try await withCheckedThrowingContinuation { slot.install($0, token: token) }
            XCTFail("The original native-track token must replay cancellation")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        slot.retire(token)
        XCTAssertNil(slot.activePhase)
        XCTAssertNil(tracksObservation)
        XCTAssertNil(statusObservation, "Retirement must release the fixed second KVO field")
        probe.value = 2
        XCTAssertEqual(tracksCallbacks.value, 1)
        XCTAssertEqual(statusCallbacks.value, 1)
    }

    func testNativeTrackWaitSlotRejectsBothObserversAfterInitialCallbackCompletes() async throws {
        for succeeds in [true, false] {
            let slot = AVPlayerPrepareWaitSlot()
            let token = try slot.begin(.nativeTracks)
            let probe = NativeTrackWaitKVOProbe()
            let tracksCallbacks = NativeTrackWaitCallbackCount()
            let statusCallbacks = NativeTrackWaitCallbackCount()
            weak var tracksObservation: NSKeyValueObservation?
            weak var statusObservation: NSKeyValueObservation?
            do {
                let result = try await withCheckedThrowingContinuation { continuation in
                    slot.install(continuation, token: token)
                    autoreleasepool {
                        let tracks = probe.observe(\.value, options: [.initial]) { _, _ in
                            tracksCallbacks.record()
                            if succeeds { slot.resolve(.success(true), token: token) }
                            else { slot.cancelCurrent() }
                        }
                        tracksObservation = tracks
                        slot.retain(tracks, token: token)
                        // The first synchronous initial callback has already won.
                        let status = probe.observe(\.value, options: [.initial]) { _, _ in
                            statusCallbacks.record()
                            slot.resolve(.success(false), token: token)
                        }
                        statusObservation = status
                        slot.retainStatus(status, token: token)
                    }
                }
                XCTAssertTrue(succeeds)
                XCTAssertTrue(result, "The second initial callback cannot replace the first terminal result")
            } catch {
                XCTAssertFalse(succeeds)
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
            XCTAssertNil(tracksObservation)
            XCTAssertNil(statusObservation, "Late status registration must invalidate rather than retain")
            probe.value = 1
            XCTAssertEqual(tracksCallbacks.value, 1)
            XCTAssertEqual(statusCallbacks.value, 1)
            XCTAssertEqual(slot.activePhase, .nativeTracks,
                           "Even an immediate terminal result must wait for physical token retirement")
            slot.retire(token)
            XCTAssertNil(slot.activePhase)
        }
    }

    func testRealEmptyNativeTrackWaitCancellationReleasesBothCallbacksAndDriverAdmission() async throws {
        try await withBlockedNativeTrackWaitDriver(outputNonce: 23_277) { driver, item, _ in
            let callbackBaseline = AVPlayerSDKCallbackLease.occupiedCount
            let finished = FinalLockedFlag()
            let waiter = Task {
                defer { finished.set() }
                try await driver.waitForNativeTracks(item: item)
            }
            defer { waiter.cancel() }
            let deadline = ContinuousClock.now + .seconds(5)
            // Cancellation exercises registered SDK observers, independently of
            // when AVPlayer decides to issue its first HTTP request.
            while (driver.prepareWait.activePhase != .nativeTracks
                   || AVPlayerSDKCallbackLease.occupiedCount != callbackBaseline + 2),
                  !finished.value, ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertEqual(driver.prepareWait.activePhase, .nativeTracks)
            XCTAssertEqual(driver.activeWaiterCount, 1)
            XCTAssertEqual(driver.player.currentItem?.status, .unknown)
            XCTAssertEqual(driver.player.currentItem?.tracks.count, 0)
            XCTAssertNil(driver.player.currentItem?.error)
            XCTAssertEqual(driver.player.rate, 0)
            XCTAssertEqual(driver.fixedTimerCount, 0)
            XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, callbackBaseline + 2)
            waiter.cancel()
            let cancellationDeadline = ContinuousClock.now + .seconds(2)
            while !finished.value, ContinuousClock.now < cancellationDeadline { await Task.yield() }
            if !finished.value {
                XCTFail("Task cancellation must end the native-track wait without an SDK event")
                driver.prepareWait.cancelCurrent()
            }
            do { try await waiter.value; XCTFail("Empty native tracks must not succeed") }
            catch { XCTAssertTrue(error is CancellationError, "\(error)") }
            XCTAssertEqual(driver.activeWaiterCount, 0)
            XCTAssertNil(driver.prepareWait.activePhase)
            XCTAssertEqual(driver.player.rate, 0)
            var retainedKVOCount = 0
            driver.prepareWait.inspectPreparationAllocations { role, _, _ in
                if role.contains("KVO wrapper") { retainedKVOCount += 1 }
            }
            XCTAssertEqual(retainedKVOCount, 0)
            let callbackDeadline = ContinuousClock.now + .seconds(2)
            while AVPlayerSDKCallbackLease.occupiedCount != callbackBaseline,
                  ContinuousClock.now < callbackDeadline {
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
            XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, callbackBaseline)
        }
    }

    func testNativeTrackSecondCallbackCapacityFailureRollsBackBeforeObservation() async throws {
        try await withBlockedNativeTrackWaitDriver(outputNonce: 23_278) { driver, item, _ in
            var occupied: [AVPlayerSDKCallbackLease] = []
            for _ in 0..<7 { occupied.append(try driver.reserveSDKCallbackLease(.seek)) }
            let charged = PlaybackResourceContextLedger.shared.chargedBytes
            XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 7)
            let finished = FinalLockedFlag()
            let waiter = Task {
                defer { finished.set() }
                try await driver.waitForNativeTracks(item: item)
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while !finished.value, ContinuousClock.now < deadline { await Task.yield() }
            if !finished.value {
                XCTFail("The second callback reservation must fail before installing a waiter")
                waiter.cancel()
                driver.prepareWait.cancelCurrent()
            }
            do { try await waiter.value; XCTFail("Only one free callback slot cannot admit two observers") }
            catch { XCTAssertEqual(error as? AVPlayerItemCoordinatorFailure, .capacityExceeded) }
            XCTAssertEqual(driver.activeWaiterCount, 0)
            XCTAssertNil(driver.prepareWait.activePhase)
            XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 7,
                           "The first temporary callback lease must be returned on second-credit failure")
            XCTAssertEqual(PlaybackResourceContextLedger.shared.chargedBytes, charged)
            var retainedKVOCount = 0
            driver.prepareWait.inspectPreparationAllocations { role, _, _ in
                if role.contains("KVO wrapper") { retainedKVOCount += 1 }
            }
            XCTAssertEqual(retainedKVOCount, 0)
            var recovered: AVPlayerSDKCallbackLease? = try driver.reserveSDKCallbackLease(.nativeTracks)
            XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 8)
            withExtendedLifetime(recovered) {}
            recovered = nil
            occupied.removeAll()
            XCTAssertEqual(AVPlayerSDKCallbackLease.occupiedCount, 0)
        }
    }

    func testPendingPrefixWaitsForAllRealPublicationsWithoutFinishingWriter() async throws {
        let gate = Task21PrefixPublicationGate()
        defer { gate.release() }
        let pending = try await Task21RealAACSeed.makePending(publicationGate: gate)
        do {
            let completed = FinalLockedFlag()
            let waiting = FinalLockedFlag()
            let readiness = Task {
                defer { completed.set() }
                try await pending.awaitMaterializedPrefix(onPending: waiting.set)
            }
            defer { readiness.cancel() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while (!gate.isHolding || !waiting.value), ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertTrue(gate.isHolding)
            XCTAssertTrue(waiting.value, "The original readiness operation must have reached its pending state")
            XCTAssertEqual(pending.sink.collectedObjectCounts.media, 5)
            XCTAssertNil(pending.writer.terminalReceipt)
            XCTAssertFalse(completed.value,
                           "An appended epoch must still wait for its held sixth real publication")
            gate.release()
            try await readiness.value
            let prefix = pending.sink.collectedObjectCounts
            XCTAssertEqual(prefix.initialization, 1)
            XCTAssertGreaterThanOrEqual(prefix.media, 6)
            XCTAssertEqual(prefix.media, pending.relay.usage.unpublishedLogicalSegmentCount)
            XCTAssertEqual(pending.writer.usage.pendingCallbackCount, 0)
            XCTAssertNil(pending.writer.terminalReceipt,
                         "Prefix readiness must not manufacture writer EOS")
            let terminal = try await pending.writer.finish()
            XCTAssertEqual(terminal.terminalReason, .finished)
            XCTAssertEqual(pending.sink.collectedObjectCounts.media, prefix.media + 1,
                           "Only the real terminal tail may arrive after prefix readiness")
            await pending.retireUnpublishedSeed()
            XCTAssertEqual(pending.relay.usage.sealedObjectByteCount, 0)
        } catch {
            gate.release()
            await pending.retireUnpublishedSeed()
            throw error
        }
    }

    func testPendingPrefixCancellationRetiresOriginalWriterAndLatePublications() async throws {
        let gate = Task21PrefixPublicationGate()
        defer { gate.release() }
        let pending = try await Task21RealAACSeed.makePending(publicationGate: gate)
        let waiting = FinalLockedFlag()
        let completed = FinalLockedFlag()
        let readiness = Task {
            defer { completed.set() }
            try await pending.awaitMaterializedPrefix(onPending: waiting.set)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (!gate.isHolding || !waiting.value), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(gate.isHolding)
        XCTAssertTrue(waiting.value)
        XCTAssertEqual(pending.sink.collectedObjectCounts.media, 5)
        readiness.cancel()
        let cancellationDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while pending.writer.terminalReceipt == nil, ContinuousClock.now < cancellationDeadline {
            await Task.yield()
        }
        XCTAssertEqual(pending.writer.terminalReceipt?.terminalReason, .cancelled,
                       "Cancellation must promptly retire the original native writer")
        XCTAssertFalse(completed.value,
                       "The caller must still own the held publication tail until its actual release")
        gate.release()
        do { try await readiness.value; XCTFail("Canceled prefix readiness must retain cancellation") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(pending.writer.terminalReceipt?.terminalReason, .cancelled)
        XCTAssertEqual(pending.writer.usage.pendingCallbackCount, 0)
        XCTAssertEqual(pending.relay.usage.reservedSlots, 0)
        XCTAssertEqual(pending.relay.usage.publicationCapabilityCount, 0)
        XCTAssertEqual(pending.relay.usage.sealedObjectByteCount, 0)
        XCTAssertEqual(pending.sink.collectedObjectCounts.initialization, 0)
        XCTAssertEqual(pending.sink.collectedObjectCounts.media, 0)
    }

    func testAACRenditionPrefixPreparesCoordinatorBeforeWriterEOS() async throws {
        let driver = Task21FakeDriver()
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: AudioServiceLeaseTestHarness.makeLifecycle(
                outputNonce: 41_250),
            itemGeneration: 19)
        let pending = try await Task21RealAACSeed.makePending(
            outputLifecycleEpoch: item.outputLifecycleEpoch)
        XCTAssertNotNil(pending.writer.aacTerminalBinding?.timelineMappingReceipt)
        XCTAssertNotNil(pending.writer.aacRenditionTerminalBinding)
        let http = try await FinalWriterTerminalHTTPFixture.startPrefix(
            pending: pending, item: item)
        defer { http.shutdown(); _ = pending.writer.cancel() }
        try await http.serveCurrentPublication()
        XCTAssertNil(pending.writer.aacRenditionTerminalBinding?.finalWriterReceipt,
                     "prefix准备时writer尚未EOS")
        let coordinator = try AVPlayerItemCoordinator(
            driver: driver, evidenceSource: http.bundle.evidenceSource)
        try coordinator.install(http.bundle.request)
        let prepared = try await coordinator.prepareCurrentItem()
        XCTAssertEqual(prepared.item, item)
        XCTAssertEqual(driver.prerollCallCount, 1)
        XCTAssertNil(driver.constrainedPlaybackEnd,
                     "prefix只能启动播放，不能伪装final endpoint")

        let timeline = prepared.identity.timelineMappingAuthority
        let offset = try timeline.writtenEffectiveBase.subtracting(
            timeline.writtenPhysicalBase)
        XCTAssertGreaterThan(offset.value, 0, "本回归必须使用非零leading trim")
        let effectiveEdge = try FMP4PresentationRange(
            start: timeline.effectivePlaybackHorizon.subtracting(
                prepared.minimumCoverageDuration),
            duration: prepared.minimumCoverageDuration)
        let physicalEdge = try FMP4PresentationRange(
            start: effectiveEdge.start.subtracting(offset),
            duration: effectiveEdge.duration)
        let observed = ObservedRenditionSetReceipt(
            preparedPlayheadIdentity: prepared.identity,
            selectionFenceRevision: 41_251,
            orderedRenditionIdentities: [pending.writer.binding.renditionIdentity])
        let coverageContext = LoopbackCoverageContext(
            preparedPlayheadIdentity: prepared.identity,
            observedRenditionSetReceipt: observed,
            renditionIdentity: pending.writer.binding.renditionIdentity)
        let evidence = try XCTUnwrap(
            http.bundle.evidenceSource.retainedCompletedPublicationEvidence())
        let wrongDomain = try XCTUnwrap(
            http.publication.store.preparationCoverageReceipt(
            owner: evidence.preparationOwner, context: coverageContext,
            requested: effectiveEdge))
        XCTAssertEqual(wrongDomain.presentationRange, effectiveEdge,
                       "夹具必须真实复现相邻段会让错误域偶然通过的审查场景")
        let verified = try XCTUnwrap(http.server.verifiedAVPlayerCoverage(
            using: evidence, context: coverageContext, requested: effectiveEdge))
        XCTAssertEqual(verified.physicalReceipt.presentationRange, physicalEdge,
                       "prefix coverage必须把有效边沿精确换算回物理decode-map边沿")
        XCTAssertNotEqual(verified.physicalReceipt.presentationRange, effectiveEdge,
                          "生产验真不得返回靠相邻段过覆盖的错误域receipt")
        XCTAssertNotEqual(verified.physicalReceipt.presentationRange,
                          wrongDomain.presentationRange)
    }
}
