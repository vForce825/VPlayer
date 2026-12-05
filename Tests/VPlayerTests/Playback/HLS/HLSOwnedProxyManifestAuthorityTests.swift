// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CommonCrypto
import Foundation
import XCTest
@testable import VPlayerPlayback

final class HLSOwnedProxyManifestAuthorityTests: XCTestCase {

    // MARK: - Init Rejection Matrix

    func testInitRejectsStaleIncompleteMismatchedAndLimitViolatingPlans() async throws {
        let masterURL = URL(string: "https://authority.test/master.m3u8")!
        let mediaURL = URL(string: "https://authority.test/media.m3u8")!
        let masterText = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nmedia.m3u8\n"
        let mediaText = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:10\n#EXTINF:4,\nseg10.ts\n"
        let transport = SourceTestTransport(responses: [
            masterURL: .init(responseURL: masterURL, data: Data(masterText.utf8)),
            mediaURL: .init(responseURL: mediaURL, data: Data(mediaText.utf8))
        ])

        // 1. Retired generated attempt -> .staleResolution
        do {
            let owned = try await makeOwnedHLS(rootURL: masterURL, transport: transport, transportMode: .proxy)
            owned.retireGeneratedAttempt()
            XCTAssertThrowsError(try HLSOwnedProxyManifestAuthority(owned: owned)) { error in
                XCTAssertEqual(error as? HLSSourceError, .staleResolution)
            }
            await owned.resolver.invalidate()
        }

        // 2. Invalidated resolver (source no longer current) -> .staleResolution
        do {
            let owned = try await makeOwnedHLS(rootURL: masterURL, transport: transport, transportMode: .proxy)
            await owned.resolver.invalidate()
            XCTAssertThrowsError(try HLSOwnedProxyManifestAuthority(owned: owned)) { error in
                XCTAssertEqual(error as? HLSSourceError, .staleResolution)
            }
        }

        // 3. Incomplete facts -> .staleResolution
        do {
            let owned = try await makeOwnedHLS(rootURL: masterURL, transport: transport, transportMode: .proxy, completeFacts: false)
            XCTAssertThrowsError(try HLSOwnedProxyManifestAuthority(owned: owned)) { error in
                XCTAssertEqual(error as? HLSSourceError, .staleResolution)
            }
            await owned.resolver.invalidate()
        }

        // 4. Mismatched owner between facts and plan -> .staleResolution
        do {
            let owned = try await makeOwnedHLS(rootURL: masterURL, transport: transport, transportMode: .proxy, mismatchedPlanOwner: true)
            XCTAssertThrowsError(try HLSOwnedProxyManifestAuthority(owned: owned)) { error in
                XCTAssertEqual(error as? HLSSourceError, .staleResolution)
            }
            await owned.resolver.invalidate()
        }

        // 5. Mismatched resolutionGeneration -> .staleResolution
        do {
            let owned = try await makeOwnedHLS(rootURL: masterURL, transport: transport, transportMode: .proxy, mismatchedFactsGeneration: true)
            XCTAssertThrowsError(try HLSOwnedProxyManifestAuthority(owned: owned)) { error in
                XCTAssertEqual(error as? HLSSourceError, .staleResolution)
            }
            await owned.resolver.invalidate()
        }

        // 6. Mismatched formatFingerprint -> .staleResolution
        do {
            let owned = try await makeOwnedHLS(rootURL: masterURL, transport: transport, transportMode: .proxy, overridePlanFingerprint: Data([0xDE, 0xAD]))
            XCTAssertThrowsError(try HLSOwnedProxyManifestAuthority(owned: owned)) { error in
                XCTAssertEqual(error as? HLSSourceError, .staleResolution)
            }
            await owned.resolver.invalidate()
        }

        // 7. Empty HLS graph -> .graphLimit
        do {
            let context = try sourceContext(url: masterURL)
            let owner = try XCTUnwrap(context.owner)
            let emptyGraph = HLSManifestGraph(rootURL: masterURL, documents: [:], aliases: [:])
            let source = ResolvedPlaybackSource(context: context, responseURL: masterURL, generation: 1, topology: .hls(emptyGraph))
            let facts = HLSCompatibilityFacts(source: source, media: [], complete: true, inspectedBytes: 0)
            let plan = HLSPlaybackPlan(owner: owner, resolutionGeneration: 1, transport: .proxy,
                video: .source, audio: .source, selectedServiceURL: nil, formatFingerprint: facts.formatFingerprint)
            let owned = HLSOwnedSourcePlan(source: source, facts: facts, plan: plan,
                resolver: URLSessionPlaybackSourceResolver(transport: transport),
                sourceCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.sourceRetention),
                factsCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention))
            XCTAssertThrowsError(try HLSOwnedProxyManifestAuthority(owned: owned)) { error in
                XCTAssertEqual(error as? HLSSourceError, .graphLimit)
            }
        }

        // 8. HLS graph with unsupportedFeatures -> .graphLimit
        do {
            let unsupportedMedia = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\"\n#EXT-X-BYTERANGE:188@0\n#EXTINF:4,\nseg.ts\n"
            let parsed = try HLSManifestGraph.parse(data: Data(unsupportedMedia.utf8), responseURL: mediaURL)
            XCTAssertFalse(parsed.unsupportedFeatures.isEmpty)
            let context = try sourceContext(url: mediaURL)
            let owner = try XCTUnwrap(context.owner)
            let source = ResolvedPlaybackSource(context: context, responseURL: mediaURL, generation: 1, topology: .hls(parsed))
            let facts = HLSCompatibilityFacts(source: source,
                media: [HLSMediaFacts(url: mediaURL, container: .mpegTS, video: nil, audio: [], hasUnsupportedTracks: false)],
                complete: true, inspectedBytes: 188)
            let plan = HLSPlaybackPlan(owner: owner, resolutionGeneration: 1, transport: .proxy,
                video: .source, audio: .source, selectedServiceURL: nil, formatFingerprint: facts.formatFingerprint)
            let owned = HLSOwnedSourcePlan(source: source, facts: facts, plan: plan,
                resolver: URLSessionPlaybackSourceResolver(transport: transport),
                sourceCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.sourceRetention),
                factsCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention))
            XCTAssertThrowsError(try HLSOwnedProxyManifestAuthority(owned: owned)) { error in
                XCTAssertEqual(error as? HLSSourceError, .graphLimit)
            }
        }

        // 9. Missing media facts for HLS media document -> .incompleteEvidence
        do {
            let owned = try await makeOwnedHLS(rootURL: masterURL, transport: transport, transportMode: .proxy, omitMediaFacts: true)
            XCTAssertThrowsError(try HLSOwnedProxyManifestAuthority(owned: owned)) { error in
                XCTAssertEqual(error as? HLSSourceError, .incompleteEvidence)
            }
            await owned.resolver.invalidate()
        }

        // 10. Raw media topology: valid sets rawMediaType & nil rootRole; wrong media URL fails with .incompleteEvidence
        do {
            let rawURL = URL(string: "https://authority.test/raw.ts")!
            let context = try sourceContext(url: rawURL)
            let owner = try XCTUnwrap(context.owner)
            let source = ResolvedPlaybackSource(context: context, responseURL: rawURL, generation: 1, topology: .media(Data([0x47])))
            let validFacts = HLSCompatibilityFacts(source: source,
                media: [HLSMediaFacts(url: rawURL, container: .mpegTS, video: nil, audio: [], hasUnsupportedTracks: false)],
                complete: true, inspectedBytes: 1)
            let validPlan = HLSPlaybackPlan(owner: owner, resolutionGeneration: 1, transport: .proxy,
                video: .source, audio: .source, selectedServiceURL: nil, formatFingerprint: validFacts.formatFingerprint)
            let validOwned = HLSOwnedSourcePlan(source: source, facts: validFacts, plan: validPlan,
                resolver: URLSessionPlaybackSourceResolver(transport: transport),
                sourceCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.sourceRetention),
                factsCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention))
            let authority = try HLSOwnedProxyManifestAuthority(owned: validOwned)
            XCTAssertNil(authority.rootRole)
            XCTAssertEqual(authority.rawMediaType, .transportStream)
            do {
                _ = try await authority.load(role: .init(index: 0), requestedURL: rawURL, protectionBudget: try HLSProxyBudget(), transport: transport)
                XCTFail("Raw media authority cannot load manifest roles")
            } catch { XCTAssertEqual(error as? HLSSourceError, .unsupportedMedia) }

            let wrongFacts = HLSCompatibilityFacts(source: source,
                media: [HLSMediaFacts(url: mediaURL, container: .mpegTS, video: nil, audio: [], hasUnsupportedTracks: false)],
                complete: true, inspectedBytes: 1)
            let wrongPlan = HLSPlaybackPlan(owner: owner, resolutionGeneration: 1, transport: .proxy,
                video: .source, audio: .source, selectedServiceURL: nil, formatFingerprint: wrongFacts.formatFingerprint)
            let wrongOwned = HLSOwnedSourcePlan(source: source, facts: wrongFacts, plan: wrongPlan,
                resolver: URLSessionPlaybackSourceResolver(transport: transport),
                sourceCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.sourceRetention),
                factsCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention))
            XCTAssertThrowsError(try HLSOwnedProxyManifestAuthority(owned: wrongOwned)) { error in
                XCTAssertEqual(error as? HLSSourceError, .incompleteEvidence)
            }
        }
    }

    // MARK: - Generated Service Endpoint Authorization

    func testGeneratedServiceEndpointAuthorizesOnlySelectedMediaRoleAndDeniesInvalidPlans() async throws {
        let masterURL = URL(string: "https://authority.test/master.m3u8")!
        let mediaURL = URL(string: "https://authority.test/media.m3u8")!
        let masterText = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nmedia.m3u8\n"
        let mediaText = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nseg0.ts\n"
        let transport = SourceTestTransport(responses: [
            masterURL: .init(responseURL: masterURL, data: Data(masterText.utf8)),
            mediaURL: .init(responseURL: mediaURL, data: Data(mediaText.utf8))
        ])

        // Valid generated service endpoint resolves to the admitted media role (not master rootRole).
        let generatedOwned = try await makeOwnedHLS(rootURL: masterURL, transport: transport, transportMode: .generated, selectedServiceURL: mediaURL)
        let generatedAuthority = try HLSOwnedProxyManifestAuthority(owned: generatedOwned)
        let endpoint = try generatedAuthority.generatedServiceEndpoint()
        XCTAssertEqual(endpoint.url, mediaURL)
        XCTAssertNotEqual(endpoint.role, generatedAuthority.rootRole)

        // Retiring the generated attempt revokes endpoint authorization via selectedMediaFacts().
        generatedOwned.retireGeneratedAttempt()
        XCTAssertThrowsError(try generatedAuthority.generatedServiceEndpoint()) { error in
            XCTAssertEqual(error as? HLSSourceError, .incompleteEvidence)
        }
        await generatedOwned.resolver.invalidate()

        // Proxy transport cannot claim a generated service endpoint.
        let proxyOwned = try await makeOwnedHLS(rootURL: masterURL, transport: transport, transportMode: .proxy, selectedServiceURL: mediaURL)
        let proxyAuthority = try HLSOwnedProxyManifestAuthority(owned: proxyOwned)
        XCTAssertThrowsError(try proxyAuthority.generatedServiceEndpoint()) { error in
            XCTAssertEqual(error as? HLSSourceError, .incompleteEvidence)
        }
        await proxyOwned.resolver.invalidate()

        // Generated plan pointing at master playlist (not a media playlist) is denied.
        let masterSelectedOwned = try await makeOwnedHLS(rootURL: masterURL, transport: transport, transportMode: .generated, selectedServiceURL: masterURL)
        let masterSelectedAuthority = try HLSOwnedProxyManifestAuthority(owned: masterSelectedOwned)
        XCTAssertThrowsError(try masterSelectedAuthority.generatedServiceEndpoint()) { error in
            XCTAssertEqual(error as? HLSSourceError, .incompleteEvidence)
        }
        await masterSelectedOwned.resolver.invalidate()

        // Generated plan with unknown URL or nil selectedServiceURL is denied.
        let unknownSelectedOwned = try await makeOwnedHLS(rootURL: masterURL, transport: transport, transportMode: .generated,
            selectedServiceURL: URL(string: "https://authority.test/unadmitted.m3u8")!)
        let unknownAuthority = try HLSOwnedProxyManifestAuthority(owned: unknownSelectedOwned)
        XCTAssertThrowsError(try unknownAuthority.generatedServiceEndpoint()) { error in
            XCTAssertEqual(error as? HLSSourceError, .incompleteEvidence)
        }
        await unknownSelectedOwned.resolver.invalidate()
    }

    // MARK: - Initial Reuse, Remote Renewal, Concurrency & Media Sequence Guard

    func testInitialReuseRemoteRenewalConcurrentStaleRejectionAndMediaSequenceMonotonicity() async throws {
        let mediaURL = URL(string: "https://authority.test/live.m3u8")!
        let initialText = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:10\n#EXTINF:4,\nseg10.ts\n"
        let transport = MutableAuthorityTransport(responses: [
            mediaURL: .init(responseURL: mediaURL, data: Data(initialText.utf8))
        ])
        let owned = try await makeOwnedHLS(rootURL: mediaURL, transport: transport, transportMode: .proxy)
        defer { Task { await owned.resolver.invalidate() } }
        let authority = try HLSOwnedProxyManifestAuthority(owned: owned)
        let role = try XCTUnwrap(authority.rootRole)
        let budget = try HLSProxyBudget()

        // First load reuses the initial document without touching transport again.
        let callsBeforeInitial = await transport.fetchCount
        let initialSnapshot = try await authority.load(role: role, requestedURL: mediaURL, protectionBudget: budget, transport: transport)
        let callsAfterInitial = await transport.fetchCount
        XCTAssertEqual(callsAfterInitial, callsBeforeInitial, "First load must reuse initial admitted document")
        XCTAssertEqual(initialSnapshot.document.segments.first?.mediaSequence, 10)
        try authority.publish(initialSnapshot) { () }

        // Out-of-bounds role is rejected.
        do {
            _ = try await authority.load(role: .init(index: 99), requestedURL: mediaURL, protectionBudget: budget, transport: transport)
            XCTFail("Out-of-bounds role must be rejected")
        } catch { XCTAssertEqual(error as? HLSSourceError, .unsupportedMedia) }

        // Second load fetches remotely and blocks concurrent loads with .staleResolution.
        let seq12Text = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:12\n#EXTINF:4,\nseg12.ts\n"
        await transport.setResponse(for: mediaURL, data: Data(seq12Text.utf8))
        let gate = AuthorityGate()
        await transport.holdNextFetch(gate)

        let firstLoad = Task { try await authority.load(role: role, requestedURL: mediaURL, protectionBudget: budget, transport: transport) }
        try await waitUntil { gate.entered }

        do {
            _ = try await authority.load(role: role, requestedURL: mediaURL, protectionBudget: budget, transport: transport)
            XCTFail("Concurrent load while pending must fail with .staleResolution")
        } catch { XCTAssertEqual(error as? HLSSourceError, .staleResolution) }

        gate.release()
        let seq12Snapshot = try await firstLoad.value
        let callsAfterRenewal = await transport.fetchCount
        XCTAssertEqual(callsAfterRenewal, callsBeforeInitial + 1)
        XCTAssertEqual(seq12Snapshot.document.segments.first?.mediaSequence, 12)
        try authority.publish(seq12Snapshot) { () }

        // Publishing an already-published snapshot fails with .staleResolution.
        XCTAssertThrowsError(try authority.publish(seq12Snapshot) { () }) { error in
            XCTAssertEqual(error as? HLSSourceError, .staleResolution)
        }

        // Media sequence rollback (11 < floor 12, even though 11 >= initial 10) is rejected by publish().
        let seq11Text = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:11\n#EXTINF:4,\nseg11.ts\n"
        await transport.setResponse(for: mediaURL, data: Data(seq11Text.utf8))
        let rollbackSnapshot = try await authority.load(role: role, requestedURL: mediaURL, protectionBudget: budget, transport: transport)
        XCTAssertThrowsError(try authority.publish(rollbackSnapshot) { () }) { error in
            XCTAssertEqual(error as? HLSSourceError, .staleResolution)
        }
        authority.abandon(rollbackSnapshot)

        // Media sequence below original initial sequence (9 < 10) is rejected during load() validation.
        let seq9Text = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:9\n#EXTINF:4,\nseg9.ts\n"
        await transport.setResponse(for: mediaURL, data: Data(seq9Text.utf8))
        do {
            _ = try await authority.load(role: role, requestedURL: mediaURL, protectionBudget: budget, transport: transport)
            XCTFail("Sequence below initial admitted floor must fail validation")
        } catch { XCTAssertEqual(error as? HLSSourceError, .incompleteEvidence) }

        // After retire(), further loads throw .staleResolution.
        authority.retire()
        do {
            _ = try await authority.load(role: role, requestedURL: mediaURL, protectionBudget: budget, transport: transport)
            XCTFail("Retired authority cannot load")
        } catch { XCTAssertEqual(error as? HLSSourceError, .staleResolution) }
    }

    // MARK: - Renew Protection Validation Matrix

    func testRenewProtectionValidatesAES128PlaintextReceiptAndRejectsSwitchesRangeAndBadKeys() async throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "progressive-h264-aac", withExtension: "ts"))
        let original = try Data(contentsOf: file)
        let plaintext = Data(original.prefix(188 * 3))
        let segmentData = Data(original.dropFirst(188 * 3))
        let key1 = Data(repeating: 0x21, count: 16)
        let iv = Data(repeating: 0x00, count: 16)
        let encryptedMap1 = try encryptAES128(plaintext, key: key1, iv: iv)

        let mediaURL = URL(string: "https://authority-aes.test/media.m3u8")!
        let keyURL = URL(string: "https://authority-aes.test/key.bin")!
        let mapURL = URL(string: "https://authority-aes.test/map.bin")!
        let segURL = URL(string: "https://authority-aes.test/seg.ts")!

        func makeManifest(encrypted: Bool, mapByteRange: String = "", keyURI: String = "key.bin") -> Data {
            let keyLine = encrypted
                ? "#EXT-X-KEY:METHOD=AES-128,URI=\"\(keyURI)\",IV=0x00000000000000000000000000000000\n"
                : ""
            let clearLine = encrypted ? "#EXT-X-KEY:METHOD=NONE\n" : ""
            let text = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n\(keyLine)#EXT-X-MAP:URI=\"map.bin\"\(mapByteRange)\n\(clearLine)#EXTINF:4,\nseg.ts\n#EXT-X-ENDLIST\n"
            return Data(text.utf8)
        }

        let transport = MutableAuthorityTransport(responses: [
            mediaURL: .init(responseURL: mediaURL, data: makeManifest(encrypted: true)),
            keyURL: .init(responseURL: keyURL, data: key1),
            mapURL: .init(responseURL: mapURL, data: encryptedMap1),
            segURL: .init(responseURL: segURL, data: segmentData)
        ])
        let context = try sourceContext(url: mediaURL)
        let resolver = URLSessionPlaybackSourceResolver(transport: transport)
        defer { Task { await resolver.invalidate() } }
        let sourceCharge = try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.sourceRetention)
        let source = try await resolver.resolve(context, reason: .initial)
        let factsCharge = try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention)
        let facts = try await HLSCompatibilityProbe(transport: transport).inspect(source, retainingFacts: factsCharge)
        XCTAssertEqual(facts.initializationReceipts.count, 1)
        let owner = try XCTUnwrap(context.owner)
        let plan = HLSPlaybackPlan(owner: owner, resolutionGeneration: source.generation, transport: .proxy,
            video: .source, audio: .source, selectedServiceURL: nil, formatFingerprint: facts.formatFingerprint)
        let owned = HLSOwnedSourcePlan(source: source, facts: facts, plan: plan, resolver: resolver,
            sourceCharge: sourceCharge, factsCharge: factsCharge)
        let authority = try HLSOwnedProxyManifestAuthority(owned: owned)
        let role = try XCTUnwrap(authority.rootRole)
        let budget = try HLSProxyBudget()

        // 1. Initial load succeeds and populates protectedBodies for key & map.
        let initial = try await authority.load(role: role, requestedURL: mediaURL, protectionBudget: budget, transport: transport)
        XCTAssertEqual(initial.protectedBodies[keyURL]?.data, key1)
        XCTAssertEqual(initial.protectedBodies[mapURL]?.data, encryptedMap1)
        try authority.publish(initial) { () }

        // 2. Valid rotated AES-128 key + re-encrypted identical plaintext succeeds.
        let key2 = Data(repeating: 0x55, count: 16)
        let encryptedMap2 = try encryptAES128(plaintext, key: key2, iv: iv)
        await transport.setResponse(for: keyURL, data: key2)
        await transport.setResponse(for: mapURL, data: encryptedMap2)
        let rotated = try await authority.load(role: role, requestedURL: mediaURL, protectionBudget: budget, transport: transport)
        XCTAssertEqual(rotated.protectedBodies[keyURL]?.data, key2)
        XCTAssertEqual(rotated.protectedBodies[mapURL]?.data, encryptedMap2)
        try authority.publish(rotated) { () }

        // 3. Plaintext mismatch (same byte count, different content encrypted with valid key) -> .unsupportedMedia.
        var tamperedPlaintext = plaintext
        tamperedPlaintext[0] ^= 0xFF
        await transport.setResponse(for: mapURL, data: try encryptAES128(tamperedPlaintext, key: key2, iv: iv))
        do {
            _ = try await authority.load(role: role, requestedURL: mediaURL, protectionBudget: budget, transport: transport)
            XCTFail("Tampered initialization plaintext must fail receipt verification")
        } catch { XCTAssertEqual(error as? HLSSourceError, .unsupportedMedia) }

        // 4. Encryption switch (AES-128 -> NONE) -> .unsupportedMedia.
        await transport.setResponse(for: mapURL, data: plaintext)
        await transport.setResponse(for: mediaURL, data: makeManifest(encrypted: false))
        do {
            _ = try await authority.load(role: role, requestedURL: mediaURL, protectionBudget: budget, transport: transport)
            XCTFail("Switching initialization encryption from AES-128 to NONE must be rejected")
        } catch { XCTAssertEqual(error as? HLSSourceError, .unsupportedMedia) }

        // 5. Encrypted initialization with BYTERANGE -> .unsupportedMedia / .incompleteEvidence.
        await transport.setResponse(for: mapURL, data: encryptedMap2)
        await transport.setResponse(for: mediaURL, data: makeManifest(encrypted: true, mapByteRange: ",BYTERANGE=\"\(encryptedMap2.count)@0\""))
        do {
            _ = try await authority.load(role: role, requestedURL: mediaURL, protectionBudget: budget, transport: transport)
            XCTFail("Encrypted BYTERANGE initialization must be rejected")
        } catch {
            XCTAssertTrue(error as? HLSSourceError == .unsupportedMedia || error as? HLSSourceError == .incompleteEvidence,
                "Unexpected error for encrypted BYTERANGE init: \(error)")
        }

        // 6. Non-16-byte key (15 bytes and 17 bytes) -> rejected before publishing.
        await transport.setResponse(for: mediaURL, data: makeManifest(encrypted: true))
        await transport.setResponse(for: keyURL, data: Data(repeating: 0x33, count: 15))
        do {
            _ = try await authority.load(role: role, requestedURL: mediaURL, protectionBudget: budget, transport: transport)
            XCTFail("15-byte AES key must be rejected")
        } catch { XCTAssertEqual(error as? HLSSourceError, .incompleteEvidence) }

        await transport.setResponse(for: keyURL, data: Data(repeating: 0x33, count: 17))
        do {
            _ = try await authority.load(role: role, requestedURL: mediaURL, protectionBudget: budget, transport: transport)
            XCTFail("17-byte AES key must be rejected")
        } catch { XCTAssertEqual(error as? HLSSourceError, .byteLimit) }
    }

    // MARK: - Master Renewal: DFS Cycle Detection & Role Conflict Rejection

    func testMasterRenewalRejectsSameRoleConflictCrossRoleCollisionAndDFSCycle() async throws {
        let masterURL = URL(string: "https://authority-dag.test/master.m3u8")!
        let mediaA = URL(string: "https://authority-dag.test/a.m3u8")!
        let mediaB = URL(string: "https://authority-dag.test/b.m3u8")!
        let mediaBody = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nseg.ts\n"
        // Original master: variants 0 & 2 share role mediaA (DAG), variant 1 maps to role mediaB.
        let initialMaster = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\na.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nb.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=3000000\na.m3u8\n"
        let transport = MutableAuthorityTransport(responses: [
            masterURL: .init(responseURL: masterURL, data: Data(initialMaster.utf8)),
            mediaA: .init(responseURL: mediaA, data: Data(mediaBody.utf8)),
            mediaB: .init(responseURL: mediaB, data: Data(mediaBody.utf8))
        ])
        let owned = try await makeOwnedHLS(rootURL: masterURL, transport: transport, transportMode: .proxy)
        defer { Task { await owned.resolver.invalidate() } }
        let authority = try HLSOwnedProxyManifestAuthority(owned: owned)
        let rootRole = try XCTUnwrap(authority.rootRole)
        let budget = try HLSProxyBudget()

        // Consume initial reuse first.
        let initial = try await authority.load(role: rootRole, requestedURL: masterURL, protectionBudget: budget, transport: transport)
        try authority.publish(initial) { () }

        // 1. Valid DAG renewal: shared role mediaA resolves to the SAME new URL a2.m3u8 in both slots.
        let mediaA2 = URL(string: "https://authority-dag.test/a2.m3u8")!
        let mediaB2 = URL(string: "https://authority-dag.test/b2.m3u8")!
        let validRenewed = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\na2.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nb2.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=3000000\na2.m3u8\n"
        await transport.setResponse(for: masterURL, data: Data(validRenewed.utf8))
        await transport.setResponse(for: mediaA2, data: Data(mediaBody.utf8))
        await transport.setResponse(for: mediaB2, data: Data(mediaBody.utf8))
        let dagSnapshot = try await authority.load(role: rootRole, requestedURL: masterURL, protectionBudget: budget, transport: transport)
        XCTAssertEqual(dagSnapshot.childRoles[mediaA2], initial.childRoles[mediaA])
        XCTAssertEqual(dagSnapshot.childRoles[mediaB2], initial.childRoles[mediaB])
        try authority.publish(dagSnapshot) { () }

        // 2. Same-role conflict: slots 0 and 2 originally shared mediaA, now point to two different URLs.
        let mediaA3 = URL(string: "https://authority-dag.test/a3.m3u8")!
        let sameRoleConflict = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\na2.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nb2.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=3000000\na3.m3u8\n"
        await transport.setResponse(for: masterURL, data: Data(sameRoleConflict.utf8))
        await transport.setResponse(for: mediaA3, data: Data(mediaBody.utf8))
        do {
            _ = try await authority.load(role: rootRole, requestedURL: masterURL, protectionBudget: budget, transport: transport)
            XCTFail("Same role pointing to two different URLs must be rejected")
        } catch { XCTAssertEqual(error as? HLSSourceError, .unsupportedMedia) }

        // 3. Cross-role collision: distinct roles mediaA and mediaB collapse to the same URL.
        let crossRoleCollision = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\na2.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\na2.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=3000000\na2.m3u8\n"
        await transport.setResponse(for: masterURL, data: Data(crossRoleCollision.utf8))
        do {
            _ = try await authority.load(role: rootRole, requestedURL: masterURL, protectionBudget: budget, transport: transport)
            XCTFail("Two distinct child roles collapsing onto one URL must be rejected")
        } catch { XCTAssertEqual(error as? HLSSourceError, .unsupportedMedia) }

        // 4. DFS cycle detection during renewal: masterA (role 0) -> masterB (role 1) -> masterA (role 0).
        let cycleA = URL(string: "https://authority-cycle.test/a.m3u8")!
        let cycleB = URL(string: "https://authority-cycle.test/b.m3u8")!
        let docA = try XCTUnwrap(HLSManifestGraph.parse(data: Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nb.m3u8\n".utf8), responseURL: cycleA).document(for: cycleA))
        let docB = try XCTUnwrap(HLSManifestGraph.parse(data: Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\na.m3u8\n".utf8), responseURL: cycleB).document(for: cycleB))
        let cyclicGraph = HLSManifestGraph(rootURL: cycleA, documents: [cycleA: docA, cycleB: docB], aliases: [cycleA: cycleA, cycleB: cycleB])
        let cycleContext = try sourceContext(url: cycleA)
        let cycleOwner = try XCTUnwrap(cycleContext.owner)
        let cycleSource = ResolvedPlaybackSource(context: cycleContext, responseURL: cycleA, generation: 1, topology: .hls(cyclicGraph))
        let cycleFacts = HLSCompatibilityFacts(source: cycleSource, media: [], complete: true, inspectedBytes: 0)
        let cyclePlan = HLSPlaybackPlan(owner: cycleOwner, resolutionGeneration: 1, transport: .proxy,
            video: .source, audio: .source, selectedServiceURL: nil, formatFingerprint: cycleFacts.formatFingerprint)
        let cycleTransport = MutableAuthorityTransport(responses: [
            cycleA: .init(responseURL: cycleA, data: docA.rawData),
            cycleB: .init(responseURL: cycleB, data: docB.rawData)
        ])
        let cycleOwned = HLSOwnedSourcePlan(source: cycleSource, facts: cycleFacts, plan: cyclePlan,
            resolver: URLSessionPlaybackSourceResolver(transport: cycleTransport),
            sourceCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.sourceRetention),
            factsCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention))
        let cycleAuthority = try HLSOwnedProxyManifestAuthority(owned: cycleOwned)
        let cycleRoot = try XCTUnwrap(cycleAuthority.rootRole)
        // Consume initial reuse so next load runs remote recursive renew().
        let cycleInitial = try await cycleAuthority.load(role: cycleRoot, requestedURL: cycleA, protectionBudget: budget, transport: cycleTransport)
        try cycleAuthority.publish(cycleInitial) { () }
        do {
            _ = try await cycleAuthority.load(role: cycleRoot, requestedURL: cycleA, protectionBudget: budget, transport: cycleTransport)
            XCTFail("DFS back-edge cycle during renewal must be rejected")
        } catch { XCTAssertEqual(error as? HLSSourceError, .unsupportedMedia) }
    }

    // MARK: - Helpers

    private func makeOwnedHLS(
        rootURL: URL,
        transport: any HLSResourceTransport,
        transportMode: HLSPlaybackPlan.Transport,
        selectedServiceURL: URL? = nil,
        completeFacts: Bool = true,
        mismatchedPlanOwner: Bool = false,
        mismatchedFactsGeneration: Bool = false,
        overridePlanFingerprint: Data? = nil,
        omitMediaFacts: Bool = false
    ) async throws -> HLSOwnedSourcePlan {
        let context = try sourceContext(url: rootURL)
        let resolver = URLSessionPlaybackSourceResolver(transport: transport)
        let source = try await resolver.resolve(context, reason: .initial)
        guard case let .hls(graph) = source.topology else { throw HLSSourceError.unsupportedMedia }
        let mediaFacts: [HLSMediaFacts] = omitMediaFacts ? [] : graph.orderedDocuments.filter { $0.kind == .media }.map {
            HLSMediaFacts(url: $0.responseURL, container: .mpegTS, video: nil, audio: [], hasUnsupportedTracks: false)
        }
        let factsSource = mismatchedFactsGeneration
            ? ResolvedPlaybackSource(context: context, responseURL: source.responseURL, generation: source.generation + 1, topology: source.topology)
            : source
        let facts = HLSCompatibilityFacts(source: factsSource, media: mediaFacts, complete: completeFacts, inspectedBytes: 188)
        let originalOwner = try XCTUnwrap(context.owner)
        let planOwner: PlaybackSourceOwner
        if mismatchedPlanOwner {
            let otherBackend = PlaybackBackendIdentity(sessionIdentity: originalOwner.backendIdentity.sessionIdentity, backendGeneration: 99)
            planOwner = PlaybackSourceOwner(backendIdentity: otherBackend, prepareNonce: 99, outputLifecycleNonce: 99)
        } else {
            planOwner = originalOwner
        }
        let plan = HLSPlaybackPlan(owner: planOwner, resolutionGeneration: source.generation, transport: transportMode,
            video: transportMode == .generated ? .remux : .source, audio: .source,
            selectedServiceURL: selectedServiceURL, formatFingerprint: overridePlanFingerprint ?? facts.formatFingerprint)
        return HLSOwnedSourcePlan(source: source, facts: facts, plan: plan, resolver: resolver,
            sourceCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.sourceRetention),
            factsCharge: try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention))
    }

    private func encryptAES128(_ data: Data, key: Data, iv: Data) throws -> Data {
        var result = Data(count: data.count + kCCBlockSizeAES128), count = 0
        let status = result.withUnsafeMutableBytes { output in data.withUnsafeBytes { input in key.withUnsafeBytes { key in iv.withUnsafeBytes { iv in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                key.baseAddress, key.count, iv.baseAddress, input.baseAddress, input.count, output.baseAddress, output.count, &count)
        } } } }
        guard status == kCCSuccess else { throw HLSSourceError.unsupportedMedia }
        result.removeSubrange(count..<result.count)
        return result
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        guard condition() else { throw HLSSourceError.deadline }
    }
}

private final class AuthorityGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false, enteredValue = false
    private var continuation: CheckedContinuation<Void, Never>?
    var entered: Bool { lock.withLock { enteredValue } }
    func wait() async {
        await withCheckedContinuation { pending in
            let immediate = lock.withLock { () -> Bool in
                enteredValue = true
                if open { return true }
                precondition(continuation == nil)
                continuation = pending
                return false
            }
            if immediate { pending.resume() }
        }
    }
    func release() {
        let pending = lock.withLock { open = true; defer { continuation = nil }; return continuation }
        pending?.resume()
    }
}

private actor MutableAuthorityTransport: HLSResourceTransport {
    private var responses: [URL: HLSResourceResponse]
    private var nextGate: AuthorityGate?
    private(set) var fetchCount = 0

    init(responses: [URL: HLSResourceResponse]) {
        self.responses = responses
    }

    func setResponse(for url: URL, data: Data) {
        responses[url] = .init(responseURL: url, data: data)
    }

    func holdNextFetch(_ gate: AuthorityGate) {
        nextGate = gate
    }

    func fetch(_ request: HLSResourceRequest) async throws -> HLSResourceResponse {
        fetchCount += 1
        if let gate = nextGate {
            nextGate = nil
            await gate.wait()
        }
        guard let response = responses[request.url] else { throw HLSSourceError.network }
        guard response.data.count <= (request.maximumTSContinuationBytes ?? request.maximumBytes) else {
            throw HLSSourceError.byteLimit
        }
        return response
    }
}
