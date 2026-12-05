// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CommonCrypto
import Foundation
import XCTest
@testable import VPlayerPlayback

final class HLSOwnedProxyTransportTests: XCTestCase {
    func testRealProxyForwardsSourceBoundaryAndRejectsRewrittenHistory() async throws {
        for rewriteHistory in [false, true] {
            let failures = OwnedProxyFailureRecorder()
            try await OwnedProxyFixture.withFixture(failure: failures.record) { fixture in
                let master = try await fixture.document(fixture.proxy.itemURL)
                let mediaURL = try XCTUnwrap(master.variants.first?.url)
                _ = try await fixture.document(mediaURL)
                await fixture.transport.insertBoundary(rewritingHistory: rewriteHistory)
                let result = try await fixture.read(mediaURL)
                XCTAssertEqual(result.1.statusCode, 502)
                XCTAssertEqual(failures.values, [rewriteHistory ? .unsupportedMedia : .sourceGenerationChanged],
                    "HTTP 错误必须同时将准确原因传入后端，不能等到普通卡顿恢复")
            }
        }
    }

    func testGeneratedManagedEndpointUsesOnlyTheAdmittedSelectedMediaRole() async throws {
        try await OwnedProxyFixture.withFixture(generated: true) { fixture in
            let media = try await fixture.document(fixture.proxy.itemURL)
            XCTAssertEqual(media.kind, .media)
            XCTAssertTrue(media.variants.isEmpty)
            XCTAssertEqual(media.segments.first?.resource.url.pathExtension, "ts")
            let calls = await fixture.transport.masterCalls
            XCTAssertEqual(calls, 1, "Generated preparation must not ask FFmpeg to choose the master service again")
        }
    }

    func testRealOwnedMasterReusesInitialDocumentAndRenewsOneHundredSignedRoleWindows() async throws {
        try await OwnedProxyFixture.withFixture { fixture in
            let initialCalls = await fixture.transport.masterCalls
            let initial = try await fixture.document(fixture.proxy.itemURL)
            let callsAfterInitial = await fixture.transport.masterCalls
            XCTAssertEqual(callsAfterInitial, initialCalls, "Initial admitted master must not be refetched")
            XCTAssertEqual(initial.variants.count, 1)
            XCTAssertEqual(initial.renditions.count, 2)
            let firstVariant = try XCTUnwrap(initial.variants.first?.url)
            let old = try await fixture.document(firstVariant)
            let oldSegment = try XCTUnwrap(old.segments.first?.resource.url)
            var held: HLSProxyResourceRegistry.Resource? = try fixture.proxy.resourceLeaseForTesting(path: oldSegment.path)
            let oldUpstream = try XCTUnwrap(held?.url)
            for _ in 0..<100 {
                let master = try await fixture.document(fixture.proxy.itemURL)
                let video = try await fixture.document(XCTUnwrap(master.variants.first?.url))
                XCTAssertEqual(video.segments.first?.resource.url.pathExtension, "ts")
                for rendition in master.renditions {
                    let child = try await fixture.document(XCTUnwrap(rendition.url))
                    XCTAssertEqual(child.segments.first?.resource.url.pathExtension,
                        rendition.attributes["TYPE"] == "SUBTITLES" ? "vtt" : "ts")
                }
                XCTAssertLessThanOrEqual(fixture.proxy.resourceCount, 32, "Three windows per original role, no signed URL history")
                XCTAssertLessThanOrEqual(fixture.proxy.admissionUsage.bytes, HLSProxyBudget.domainBytes)
            }
            XCTAssertEqual(held?.url, oldUpstream, "A held transfer cannot be retargeted by a new signature")
            let retainedBytes = fixture.proxy.admissionUsage.bytes
            held = nil
            XCTAssertLessThan(fixture.proxy.admissionUsage.bytes, retainedBytes)
            let headers = await fixture.transport.observedHeaderOrigins
            XCTAssertTrue(headers.contains { $0.0 == "signed-fixture.invalid" && $0.1 == "fixture credential" })
            XCTAssertTrue(headers.contains { $0.0 == "other-fixture.invalid" && $0.1 == nil })
        }
    }

    func testServedAESKeyBindsValidatedBytesAcrossSameURLRenewalsAndLastTransferAlias() async throws {
        try await OwnedProxyFixture.withFixture { fixture in
            let master = try await fixture.document(fixture.proxy.itemURL)
            let mediaURL = try XCTUnwrap(master.variants.first?.url)
            let initial = try await fixture.document(mediaURL)
            let oldKeyURL = try XCTUnwrap(initial.references.first { $0.kind == .key }?.url)
            var oldLease: HLSProxyResourceRegistry.Resource? = try fixture.proxy.resourceLeaseForTesting(path: oldKeyURL.path)
            let firstBytes = try XCTUnwrap(oldLease?.protectedBody?.data)
            await fixture.transport.setKey(0x42)
            let beforeRead = await fixture.transport.keyCalls
            let oldRead = try await fixture.read(oldKeyURL)
            XCTAssertEqual(oldRead.0, firstBytes, "The serving path must use the admitted response, not refetch a mutable key URL")
            let callsAfterRead = await fixture.transport.keyCalls
            XCTAssertEqual(callsAfterRead, beforeRead)
            let renewed = try await fixture.document(mediaURL)
            let newKeyURL = try XCTUnwrap(renewed.references.first { $0.kind == .key }?.url)
            XCTAssertNotEqual(newKeyURL, oldKeyURL, "Same upstream key locator has a fresh immutable response identity")
            await fixture.transport.setKey(0x63)
            let newRead = try await fixture.read(newKeyURL)
            XCTAssertEqual(newRead.0, Data(repeating: 0x42, count: 16))
            let oldReadAgain = try await fixture.read(oldKeyURL)
            XCTAssertEqual(oldReadAgain.0, firstBytes)
            let head = try await fixture.read(newKeyURL, method: "HEAD")
            XCTAssertTrue(head.0.isEmpty)
            XCTAssertEqual(head.1.value(forHTTPHeaderField: "Content-Length"), "16")
            let ranged = try await fixture.read(newKeyURL, range: "bytes=4-7")
            XCTAssertEqual(ranged.1.statusCode, 206)
            XCTAssertEqual(ranged.0, Data(repeating: 0x42, count: 4))
            for index in 0..<4 {
                await fixture.transport.setKey(UInt8(0x70 + index))
                _ = try await fixture.document(mediaURL)
            }
            XCTAssertEqual(oldLease?.protectedBody?.data, firstBytes)
            let heldCharge = fixture.proxy.admissionUsage.bytes
            oldLease = nil
            XCTAssertLessThan(fixture.proxy.admissionUsage.bytes, heldCharge, "Old response bytes release only after the last held transfer alias")
        }
    }

    func testHeldProtectedHTTPTransferKeepsOldBytesWhileNewWindowsPublishAndCancellationJoins() async throws {
        try await OwnedProxyFixture.withFixture { fixture in
            let master = try await fixture.document(fixture.proxy.itemURL)
            let media = try XCTUnwrap(master.variants.first?.url)
            let document = try await fixture.document(media)
            let key = try XCTUnwrap(document.references.first { $0.kind == .key }?.url)
            let gate = OwnedProxyGate(); fixture.gates.append(gate)
            fixture.proxy.holdProtectedTransferForTesting { path in if path == key.path { await gate.wait() } }
            let read = fixture.spawnRead(key)
            try await fixture.until { gate.entered }
            for index in 0..<4 {
                await fixture.transport.setKey(UInt8(0x30 + index))
                _ = try await fixture.document(media)
            }
            gate.release()
            let result = try await read.value
            XCTAssertEqual(result.0, Data(repeating: 0x11, count: 16))
            let secondGate = OwnedProxyGate(); fixture.gates.append(secondGate)
            let current = try await fixture.document(media)
            let currentKey = try XCTUnwrap(current.references.first { $0.kind == .key }?.url)
            fixture.proxy.holdProtectedTransferForTesting { _ in await secondGate.wait() }
            let heldRead = fixture.spawnRead(currentKey)
            try await fixture.until { secondGate.entered }
            heldRead.cancel()
            secondGate.release()
            _ = await heldRead.result
        }
    }

    func testHeldSignedRefreshCannotPublishAfterOriginalSourceInvalidation() async throws {
        try await OwnedProxyFixture.withFixture { fixture in
            _ = try await fixture.document(fixture.proxy.itemURL)
            let count = fixture.proxy.resourceCount
            let gate = OwnedProxyGate(); fixture.gates.append(gate)
            await fixture.transport.holdNextMaster(gate)
            let request = fixture.spawnRead(fixture.proxy.itemURL)
            try await fixture.until { gate.entered }
            await fixture.resolver.invalidate()
            gate.release()
            let response = try await request.value
            XCTAssertEqual(response.1.statusCode, 502)
            XCTAssertEqual(fixture.proxy.resourceCount, count, "A canceled original owner must not publish a refreshed window")
        }
    }

    // MARK: - Protection Binding

    func testRealPaidMAPReceiptBindsActuallyServedInitialAndRenewedBytesIncludingSameURLKeys() async throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "progressive-h264-aac", withExtension: "ts"))
        let original = try Data(contentsOf: file)
        let plaintext = Data(original.prefix(188 * 3)), segment = Data(original.dropFirst(188 * 3))
        for encrypted in [false, true] {
            var key = Data(repeating: 0x11, count: 16)
            let iv = Data(repeating: 0, count: 16)
            var transported = encrypted ? try encryptAES128(plaintext, key: key, iv: iv) : plaintext
            let keyLine = encrypted ? "#EXT-X-KEY:METHOD=AES-128,URI=\"key\",IV=0x00000000000000000000000000000000\n" : ""
            let mapRange = encrypted ? "" : ",BYTERANGE=\"\(plaintext.count)@0\""
            let segmentClear = encrypted ? "#EXT-X-KEY:METHOD=NONE\n" : ""
            let manifest = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n\(keyLine)#EXT-X-MAP:URI=\"map\"\(mapRange)\n\(segmentClear)#EXTINF:4,\nsegment\n#EXT-X-ENDLIST\n"
            let origin = try NativeHLSHTTPFixture(resources: [
                "/media": .init(data: Data(manifest.utf8), contentType: "application/vnd.apple.mpegurl"),
                "/map": .init(data: transported, contentType: "application/octet-stream"),
                "/key": .init(data: key, contentType: "application/octet-stream"),
                "/segment": .init(data: segment, contentType: "video/mp2t")], credential: "map fixture")
            let context = try sourceContext(url: origin.url("media"), attributes: ["Authorization": "map fixture"])
            let resolver = URLSessionPlaybackSourceResolver()
            var proxy: HLSProxySession?
            let client = URLSession(configuration: .ephemeral)
            var failure: (any Error)?
            do {
                let sourceCharge = try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.sourceRetention)
                let source = try await resolver.resolve(context, reason: .initial)
                let factsCharge = try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention)
                let facts = try await HLSCompatibilityProbe().inspect(source, retainingFacts: factsCharge)
                XCTAssertEqual(facts.initializationReceipts.count, 1, "Must use authentic concrete inspected MAP proof")
                XCTAssertEqual(facts.media.first?.container, .mpegTS, "MAP does not imply ISO BMFF")
                let owner = try XCTUnwrap(context.owner)
                let plan = HLSPlaybackPlan(owner: owner, resolutionGeneration: source.generation, transport: .proxy,
                    video: .source, audio: .source, selectedServiceURL: nil, formatFingerprint: facts.formatFingerprint)
                let owned = HLSOwnedSourcePlan(source: source, facts: facts, plan: plan, resolver: resolver,
                    sourceCharge: sourceCharge, factsCharge: factsCharge)
                let live = try await HLSByteProxy.start(source: source,
                    lifecycle: .init(backendIdentity: owner.backendIdentity, outputNonce: owner.outputLifecycleNonce),
                    resolver: resolver, sourceRetention: sourceCharge, manifestAuthority: owned.makeProxyManifestAuthority())
                proxy = live
                let initial = try await fetchPlaylist(client, url: live.itemURL)
                let oldMap = try XCTUnwrap(initial.segments.first?.initialization)
                XCTAssertEqual(oldMap.url.pathExtension, "ts")
                var oldLease: HLSProxyResourceRegistry.Resource? = try live.resourceLeaseForTesting(path: oldMap.url.path)
                let originalTransported = transported
                origin.replace("/map", resource: .init(data: Data(repeating: 0xEE, count: transported.count), contentType: "application/octet-stream"))
                origin.replace("/key", resource: .init(data: Data(repeating: 0xEF, count: 16), contentType: "application/octet-stream"))
                let firstRead = try await readResource(client, resource: oldMap)
                XCTAssertEqual(firstRead.0, originalTransported, "Validated MAP bytes, not later origin bytes, must be served")
                if encrypted {
                    let oldKey = try XCTUnwrap(initial.references.first { $0.kind == .key }?.url)
                    let oldKeyData = try await client.data(from: oldKey).0
                    XCTAssertEqual(oldKeyData, key)
                    XCTAssertEqual(try HLSAES128Preflight.decrypt(firstRead.0, key: oldKeyData, iv: iv), plaintext)
                } else {
                    XCTAssertEqual(firstRead.1.statusCode, 206)
                    XCTAssertEqual(firstRead.1.value(forHTTPHeaderField: "Content-Range"), "bytes 0-\(plaintext.count - 1)/\(plaintext.count)")
                    var head = URLRequest(url: oldMap.url); head.httpMethod = "HEAD"
                    let result = try await client.data(for: head)
                    XCTAssertTrue(result.0.isEmpty)
                    XCTAssertEqual((result.1 as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length"), String(plaintext.count))
                }
                for index in 0..<5 {
                    key = Data(repeating: UInt8(0x30 + index), count: 16)
                    transported = encrypted ? try encryptAES128(plaintext, key: key, iv: iv) : plaintext
                    origin.replace("/key", resource: .init(data: key, contentType: "application/octet-stream"))
                    origin.replace("/map", resource: .init(data: transported, contentType: "application/octet-stream"))
                    let renewed = try await fetchPlaylist(client, url: live.itemURL)
                    let map = try XCTUnwrap(renewed.segments.first?.initialization)
                    XCTAssertNotEqual(map.url, oldMap.url, "Every renewal binds a new response even when original URLs are identical")
                    origin.replace("/map", resource: .init(data: Data(repeating: 0xAA, count: transported.count), contentType: "application/octet-stream"))
                    origin.replace("/key", resource: .init(data: Data(repeating: 0xBB, count: 16), contentType: "application/octet-stream"))
                    let served = try await readResource(client, resource: map)
                    XCTAssertEqual(served.0, transported)
                    if encrypted {
                        let keyURL = try XCTUnwrap(renewed.references.first { $0.kind == .key }?.url)
                        let servedKey = try await client.data(from: keyURL).0
                        XCTAssertEqual(servedKey, key)
                        XCTAssertEqual(try HLSAES128Preflight.decrypt(served.0, key: servedKey, iv: iv), plaintext)
                    }
                    XCTAssertLessThanOrEqual(live.admissionUsage.bytes, HLSProxyBudget.domainBytes)
                }
                XCTAssertEqual(oldLease?.protectedBody?.data, originalTransported)
                let beforeRelease = live.admissionUsage.bytes
                oldLease = nil
                XCTAssertLessThan(live.admissionUsage.bytes, beforeRelease)
                XCTAssertEqual(origin.deniedCount, 0, "Scoped original-origin credentials must survive all validated resource reads")
                let rejected = try await client.data(from: live.itemURL)
                XCTAssertEqual((rejected.1 as? HTTPURLResponse)?.statusCode, 502)
            } catch { failure = error }
            await resolver.invalidate()
            if let proxy { let joined = await proxy.retire(); XCTAssertTrue(joined) }
            client.invalidateAndCancel(); await origin.close()
            if let failure { throw failure }
        }
    }

    // MARK: - Resource Registry & Manifest Rewriting

    func testSignedLocatorWindowsStayBoundedByOriginalRoleAndPreserveOldLease() throws {
        let context = try sourceContext()
        let source = ResolvedPlaybackSource(context: context, responseURL: context.entryURL, generation: 1, topology: .media(Data([0x47])))
        let budget = try HLSProxyBudget()
        let registry = try HLSProxyResourceRegistry(source: source, budget: budget)
        let role = HLSProxyManifestRole(index: 0)
        try registry.beginManifestUpdate(role: role)
        let old = try registry.register(url: URL(string: "https://example.test/old?signature=original")!, kind: .segment, mediaType: .transportStream)
        registry.finishManifestUpdate()
        var held: HLSProxyResourceRegistry.Resource? = try registry.lease(path: old)
        for index in 0..<100 {
            try registry.beginManifestUpdate(documentURL: URL(string: "https://example.test/playlist?signature=\(index)")!, role: role)
            _ = try registry.register(url: URL(string: "https://example.test/part?signature=\(index)")!, kind: .segment, mediaType: .transportStream)
            registry.finishManifestUpdate()
            XCTAssertLessThanOrEqual(registry.entryCount, 3)
            XCTAssertLessThanOrEqual(budget.usage.bytes, HLSProxyBudget.domainBytes)
        }
        XCTAssertEqual(held?.url.query, "signature=original")
        XCTAssertThrowsError(try registry.lease(path: old))
        let retained = budget.usage.bytes
        held = nil
        XCTAssertLessThan(budget.usage.bytes, retained)
        registry.retire()
        XCTAssertEqual(budget.usage.bytes, 128 * 1_024)
    }

    func testIndependentAudioRoleSurvivesVideoReloads() throws {
        let context = try sourceContext()
        let source = ResolvedPlaybackSource(context: context, responseURL: context.entryURL, generation: 1, topology: .media(Data([0x47])))
        let registry = try HLSProxyResourceRegistry(source: source, budget: HLSProxyBudget())
        try registry.beginManifestUpdate(role: .init(index: 1))
        let audio = try registry.register(url: URL(string: "https://example.test/audio")!, kind: .segment, mediaType: .aac)
        registry.finishManifestUpdate()
        for index in 0..<100 {
            try registry.beginManifestUpdate(role: .init(index: 0))
            _ = try registry.register(url: URL(string: "https://example.test/video/\(index)")!, kind: .segment, mediaType: .transportStream)
            registry.finishManifestUpdate()
        }
        XCTAssertEqual(try registry.lease(path: audio).url.path, "/audio")
        XCTAssertLessThanOrEqual(registry.entryCount, 4)
    }

    func testMapDoesNotGuessMP4AndOriginalRangesRemainUnchanged() throws {
        let context = try sourceContext()
        let text = "#EXTM3U\n#EXT-X-MAP:URI=\"bytes?signature=original\",BYTERANGE=\"188@0\"\n#EXT-X-BYTERANGE:376@188\n#EXTINF:1,\nbytes?signature=original\n"
        let graph = try HLSManifestGraph.parse(data: Data(text.utf8), responseURL: context.entryURL)
        let source = ResolvedPlaybackSource(context: context, responseURL: context.entryURL, generation: 1, topology: .hls(graph))
        let registry = try HLSProxyResourceRegistry(source: source, budget: HLSProxyBudget())
        let bytes = try HLSManifestRewriter.rewrite(XCTUnwrap(graph.document(for: graph.rootURL)), registry: registry, mediaType: .transportStream)
        let rewritten = try HLSManifestGraph.parse(data: bytes, responseURL: context.entryURL)
        let segment = try XCTUnwrap(rewritten.document(for: rewritten.rootURL)?.segments.first)
        XCTAssertEqual(segment.initialization?.url.pathExtension, "ts")
        XCTAssertEqual(segment.range, HLSByteRange(offset: 188, length: 376))
        XCTAssertEqual(segment.initialization?.range, HLSByteRange(offset: 0, length: 188))
        XCTAssertEqual(try registry.lease(path: segment.resource.url.path).url.query, "signature=original")
        let request = try LoopbackRequestParser.parseComplete(Data("GET \(segment.resource.url.path) HTTP/1.1\r\nHost: 127.0.0.1:8888\r\n\r\n".utf8))
        XCTAssertNoThrow(try HLSProxyHTTP.authorize(request, port: 8888, prefix: registry.prefix))
    }

    func testTransportComparisonKeepsUnknownQuotedAttributesWhileAESLocatorsRenew() throws {
        let url = URL(string: "https://example.test/master")!
        func master(_ version: Int, note: String) throws -> HLSManifestGraph.Document {
            let text = "#EXTM3U\n#EXT-X-SESSION-KEY:METHOD=AES-128,URI=\"key?version=\(version)\",IV=0x\(version),X-NOTE=\"\(note)\"\n#EXT-X-STREAM-INF:BANDWIDTH=1\nchild?version=\(version)\n"
            return try XCTUnwrap(HLSManifestGraph.parse(data: Data(text.utf8), responseURL: url).document(for: url))
        }
        let original = try master(1, note: "same,IV=retained")
        XCTAssertEqual(try HLSManifestRewriter.masterTransportSkeleton(original), try HLSManifestRewriter.masterTransportSkeleton(master(2, note: "same,IV=retained")))
        XCTAssertNotEqual(try HLSManifestRewriter.masterTransportSkeleton(original), try HLSManifestRewriter.masterTransportSkeleton(master(3, note: "same,IV=changed")))
    }

    func testManifestRewriterHandlesQuotedCommaKeysUnclosedQuotesInvalidRangesAndSizeLimits() throws {
        let url = URL(string: "https://example.test/media.m3u8")!
        let quotedCommaMedia = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-KEY:METHOD=AES-128,URI=\"key?v=1\",X-META=\"com.example,v1\",IV=0x00000000000000000000000000000001\n#EXTINF:4,\nseg.ts\n"
        let doc1 = try XCTUnwrap(HLSManifestGraph.parse(data: Data(quotedCommaMedia.utf8), responseURL: url).document(for: url))
        let quotedCommaRenewed = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-KEY:METHOD=AES-128,URI=\"key?v=2\",X-META=\"com.example,v1\",IV=0x00000000000000000000000000000002\n#EXTINF:4,\nseg.ts\n"
        let doc2 = try XCTUnwrap(HLSManifestGraph.parse(data: Data(quotedCommaRenewed.utf8), responseURL: url).document(for: url))
        XCTAssertEqual(try HLSManifestRewriter.protectionContracts(doc1), try HLSManifestRewriter.protectionContracts(doc2))
        XCTAssertThrowsError(try HLSManifestRewriter.masterTransportSkeleton(doc1)) { error in
            XCTAssertEqual(error as? HLSSourceError, .unsupportedMedia)
        }

        // Unclosed quote in #EXT-X-KEY line throws .malformedManifest during transport skeleton parsing.
        let unclosedRaw = Data("#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"key\",KEYFORMAT=\"unclosed\n#EXTINF:4,\nseg.ts\n".utf8)
        let unclosedDoc = HLSManifestGraph.Document(responseURL: url, rawData: unclosedRaw, kind: .media,
            variants: [], iframeVariants: [], renditions: [], references: [], segments: [], unsupportedFeatures: [])
        XCTAssertThrowsError(try HLSManifestRewriter.protectionContracts(unclosedDoc)) { error in
            XCTAssertEqual(error as? HLSSourceError, .malformedManifest)
        }

        // Out-of-order references sort cleanly, whereas overlapping or out-of-bounds byteRanges throw .malformedManifest.
        let context = try sourceContext(url: url)
        let source = ResolvedPlaybackSource(context: context, responseURL: url, generation: 1, topology: .media(Data([0x47])))
        let registry = try HLSProxyResourceRegistry(source: source, budget: HLSProxyBudget())
        let segURL1 = URL(string: "https://example.test/a.ts")!
        let segURL2 = URL(string: "https://example.test/b.ts")!
        let rawTwo = Data("#EXTM3U\n#EXTINF:1,\na.ts\n#EXTINF:1,\nb.ts\n".utf8)
        let rangeA = rawTwo.range(of: Data("a.ts".utf8))!
        let rangeB = rawTwo.range(of: Data("b.ts".utf8))!
        let outOfOrderDoc = HLSManifestGraph.Document(responseURL: url, rawData: rawTwo, kind: .media,
            variants: [], iframeVariants: [], renditions: [],
            references: [
                .init(kind: .segment, url: segURL2, originalURI: "b.ts", byteRange: rangeB),
                .init(kind: .segment, url: segURL1, originalURI: "a.ts", byteRange: rangeA)
            ], segments: [], unsupportedFeatures: [])
        let rewrittenOutOfOrder = try HLSManifestRewriter.rewrite(outOfOrderDoc, registry: registry, mediaType: .transportStream)
        let parsedOutOfOrder = try XCTUnwrap(HLSManifestGraph.parse(data: rewrittenOutOfOrder, responseURL: url).document(for: url))
        XCTAssertEqual(parsedOutOfOrder.segments.count, 2)

        let overlappingDoc = HLSManifestGraph.Document(responseURL: url, rawData: rawTwo, kind: .media,
            variants: [], iframeVariants: [], renditions: [],
            references: [
                .init(kind: .segment, url: segURL1, originalURI: "a.ts", byteRange: rangeA),
                .init(kind: .segment, url: segURL2, originalURI: "b.ts", byteRange: (rangeA.lowerBound + 1)..<rangeA.upperBound)
            ], segments: [], unsupportedFeatures: [])
        XCTAssertThrowsError(try HLSManifestRewriter.rewrite(overlappingDoc, registry: registry)) { error in
            XCTAssertEqual(error as? HLSSourceError, .malformedManifest)
        }

        let oobDoc = HLSManifestGraph.Document(responseURL: url, rawData: rawTwo, kind: .media,
            variants: [], iframeVariants: [], renditions: [],
            references: [.init(kind: .segment, url: segURL1, originalURI: "a.ts", byteRange: 0..<(rawTwo.count + 5))],
            segments: [], unsupportedFeatures: [])
        XCTAssertThrowsError(try HLSManifestRewriter.rewrite(oobDoc, registry: registry)) { error in
            XCTAssertEqual(error as? HLSSourceError, .malformedManifest)
        }

        // Missing protected body when protectedBodies dictionary is non-nil throws .incompleteEvidence.
        XCTAssertThrowsError(try HLSManifestRewriter.rewrite(doc1, registry: registry, protectedBodies: [:])) { error in
            XCTAssertEqual(error as? HLSSourceError, .incompleteEvidence)
        }

        // Rewriting a playlist whose rewritten path expands beyond maximumPlaylistBytes throws .byteLimit.
        var nearLimit = Data("#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\na\n#".utf8)
        let uriRange = nearLimit.range(of: Data("\na\n".utf8))!
        let exactURIRange = (uriRange.lowerBound + 1)..<(uriRange.lowerBound + 2)
        nearLimit.append(Data(repeating: 0x78, count: HLSManifestGraph.maximumPlaylistBytes - nearLimit.count))
        let oversizeGrowthDoc = HLSManifestGraph.Document(responseURL: url, rawData: nearLimit, kind: .media,
            variants: [], iframeVariants: [], renditions: [],
            references: [.init(kind: .segment, url: segURL1, originalURI: "a", byteRange: exactURIRange)],
            segments: [], unsupportedFeatures: [])
        XCTAssertThrowsError(try HLSManifestRewriter.rewrite(oversizeGrowthDoc, registry: registry)) { error in
            XCTAssertEqual(error as? HLSSourceError, .byteLimit)
        }
    }

    func testProxyHTTPAuthorizationAndHeaderValidationMatrix() throws {
        let prefix = "/proxy/0123456789abcdef0123456789abcdef/"
        func parse(_ raw: String) throws -> LoopbackHTTPRequest {
            try LoopbackRequestParser.parseComplete(Data(raw.utf8))
        }

        // Accepted GET, HEAD, and single Range requests.
        XCTAssertNoThrow(try HLSProxyHTTP.authorize(parse("GET \(prefix)1.m3u8 HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n"), port: 8080, prefix: prefix))
        XCTAssertNoThrow(try HLSProxyHTTP.authorize(parse("HEAD \(prefix)42.ts HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nRange: bytes=0-187\r\n\r\n"), port: 8080, prefix: prefix))

        // Rejected matrix: bad method, host, prefix, id, extension, duplicate Range, conditional headers.
        let rejectedRequests = [
            "POST \(prefix)1.ts HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n",
            "GET \(prefix)1.ts HTTP/1.1\r\nHost: 127.0.0.1:9999\r\n\r\n",
            "GET \(prefix)1.ts HTTP/1.1\r\nHost: localhost:8080\r\n\r\n",
            "GET /wrong/1.ts HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n",
            "GET \(prefix).ts HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n",
            "GET \(prefix)abc.ts HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n",
            "GET \(prefix)1.2.ts HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n",
            "GET \(prefix)1.exe HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n",
            "GET \(prefix)1.ts HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nRange: bytes=0-1\r\nRange: bytes=2-3\r\n\r\n",
            "GET \(prefix)1.ts HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nIf-Range: \"etag\"\r\n\r\n",
            "GET \(prefix)1.ts HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nIf-None-Match: \"etag\"\r\n\r\n",
            "GET \(prefix)1.ts HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nIf-Modified-Since: Wed, 21 Oct 2015 07:28:00 GMT\r\n\r\n"
        ]
        for raw in rejectedRequests {
            let parsed = try parse(raw)
            XCTAssertThrowsError(try HLSProxyHTTP.authorize(parsed, port: 8080, prefix: prefix), "Must reject: \(raw)") { error in
                XCTAssertEqual(error as? HLSSourceError, .invalidURL)
            }
        }

        // validateEncoding, contentRange, and validatedRange matrices.
        XCTAssertNoThrow(try HLSProxyHTTP.validateEncoding(nil))
        XCTAssertNoThrow(try HLSProxyHTTP.validateEncoding("identity"))
        XCTAssertNoThrow(try HLSProxyHTTP.validateEncoding("IDENTITY"))
        for badEncoding in ["gzip", "br", "deflate"] {
            XCTAssertThrowsError(try HLSProxyHTTP.validateEncoding(badEncoding)) { error in
                XCTAssertEqual(error as? HLSSourceError, .unsupportedMedia)
            }
        }
        let parsedCR = try HLSProxyHTTP.contentRange("bytes 0-9/10")
        XCTAssertEqual(parsedCR.first, 0); XCTAssertEqual(parsedCR.last, 9); XCTAssertEqual(parsedCR.total, 10)
        for badCR in ["items 0-9/10", "bytes 0-9", "bytes 5-2/10", "bytes 0-10/10", "bytes 0-9/*", "bytes -1-5/10"] {
            XCTAssertThrowsError(try HLSProxyHTTP.contentRange(badCR)) { error in
                XCTAssertEqual(error as? HLSSourceError, .network)
            }
        }
        XCTAssertEqual(try HLSProxyHTTP.validatedRange("bytes=0-10"), "bytes=0-10")
        XCTAssertNil(try HLSProxyHTTP.validatedRange("bytes=0-10,20-30"))
        XCTAssertNil(try HLSProxyHTTP.validatedRange(nil))
    }

    func testByteProxyReturns503OnConcurrentManifestAndHandlesIdempotentRetireAndStartGuards() async throws {
        // 1. Concurrent manifest request receives HTTP 503 while first renewal is in flight.
        try await OwnedProxyFixture.withFixture { fixture in
            _ = try await fixture.document(fixture.proxy.itemURL)
            let gate = OwnedProxyGate(); fixture.gates.append(gate)
            await fixture.transport.holdNextMaster(gate)
            let first = fixture.spawnRead(fixture.proxy.itemURL)
            try await fixture.until { gate.entered }

            let concurrent = try await fixture.read(fixture.proxy.itemURL)
            XCTAssertEqual(concurrent.1.statusCode, 503, "Second simultaneous manifest refresh must be rejected with 503")

            gate.release()
            let firstResult = try await first.value
            XCTAssertEqual(firstResult.1.statusCode, 200)

            // Double retire() is idempotent and joins cleanly.
            let retiredFirst = await fixture.proxy.retire()
            let retiredSecond = await fixture.proxy.retire()
            XCTAssertTrue(retiredFirst)
            XCTAssertTrue(retiredSecond)
        }

        // 2. Start validation guards: mismatched lifecycle owner (.unboundOwner) and generated without authority (.incompleteEvidence).
        let url = URL(string: "https://example.test/master.m3u8")!
        let graph = try HLSManifestGraph.parse(data: Data("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nseg.ts\n".utf8), responseURL: url)
        let context = try sourceContext(url: url)
        let owner = try XCTUnwrap(context.owner)
        let source = ResolvedPlaybackSource(context: context, responseURL: url, generation: 1, topology: .hls(graph))
        let resolver = URLSessionPlaybackSourceResolver(transport: SourceTestTransport(responses: [:]))

        let wrongLifecycle = OutputLifecycleEpoch(backendIdentity: owner.backendIdentity, outputNonce: owner.outputLifecycleNonce + 1)
        do {
            _ = try await HLSByteProxy.start(source: source, lifecycle: wrongLifecycle, resolver: resolver)
            XCTFail("Mismatched lifecycle nonce must be rejected")
        } catch { XCTAssertEqual(error as? HLSSourceError, .unboundOwner) }

        let validLifecycle = OutputLifecycleEpoch(backendIdentity: owner.backendIdentity, outputNonce: owner.outputLifecycleNonce)
        do {
            _ = try await HLSByteProxy.start(source: source, lifecycle: validLifecycle, resolver: resolver, useGeneratedSelectedService: true)
            XCTFail("Generated selected service without authority must be rejected")
        } catch { XCTAssertEqual(error as? HLSSourceError, .incompleteEvidence) }

        // 3. Retired registry throws .retired on lease (the error that maps to HTTP 410 in HLSByteProxy).
        let budget = try HLSProxyBudget()
        let registry = try HLSProxyResourceRegistry(source: source, budget: budget)
        let path = try registry.register(url: url, kind: .segment, mediaType: .transportStream)
        registry.retire()
        XCTAssertThrowsError(try registry.lease(path: path)) { error in
            XCTAssertEqual(error as? HLSSourceError, .retired)
        }
        await resolver.invalidate()
    }

    func testStartInsideAlreadyCancelledTaskReturnsCancellationWithoutDeadlock() async throws {
        let url = URL(string: "https://example.test/cancelled-start.m3u8")!
        let graph = try HLSManifestGraph.parse(
            data: Data("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nseg.ts\n".utf8),
            responseURL: url
        )
        let context = try sourceContext(url: url)
        let owner = try XCTUnwrap(context.owner)
        let source = ResolvedPlaybackSource(context: context, responseURL: url, generation: 1, topology: .hls(graph))
        let lifecycle = OutputLifecycleEpoch(backendIdentity: owner.backendIdentity, outputNonce: owner.outputLifecycleNonce)
        let resolver = URLSessionPlaybackSourceResolver(transport: SourceTestTransport(responses: [:]))
        defer { Task { await resolver.invalidate() } }

        // 1. Pre-cancelled Task must exit promptly with CancellationError (not hang in retire()
        //    waiting for an unstarted NWListener to emit .cancelled).
        let cancelledStartDone = expectation(description: "pre-cancelled HLSByteProxy.start completes promptly")
        let preCancelledTask = Task<Error?, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                let session = try await HLSByteProxy.start(source: source, lifecycle: lifecycle, resolver: resolver)
                _ = await session.retire()
                cancelledStartDone.fulfill()
                return nil
            } catch {
                cancelledStartDone.fulfill()
                return error
            }
        }
        await fulfillment(of: [cancelledStartDone], timeout: 3)
        let preCancelledError = await preCancelledTask.value
        XCTAssertTrue(
            preCancelledError is CancellationError,
            "Expected CancellationError from pre-cancelled start, got: \(String(describing: preCancelledError))"
        )

        // 2. Concurrent cancellation racing against start() must never hang or leak sessions.
        let raceDone = expectation(description: "concurrent start/cancel races complete promptly")
        let raceTask = Task<Int, Never> {
            var completed = 0
            for iteration in 0..<16 {
                let starter = Task<HLSProxySession?, Error> {
                    try await HLSByteProxy.start(source: source, lifecycle: lifecycle, resolver: resolver)
                }
                if iteration.isMultiple(of: 2) {
                    starter.cancel()
                } else {
                    await Task.yield()
                    starter.cancel()
                }
                do {
                    if let session = try await starter.value {
                        let retired = await session.retire()
                        XCTAssertTrue(retired)
                    }
                } catch is CancellationError {
                    // Expected cancellation outcome.
                } catch {
                    XCTFail("Unexpected error during concurrent start cancellation: \(error)")
                }
                completed += 1
            }
            raceDone.fulfill()
            return completed
        }
        await fulfillment(of: [raceDone], timeout: 10)
        let completedIterations = await raceTask.value
        XCTAssertEqual(completedIterations, 16)
        await resolver.invalidate()
    }

    func testProtectedBodyByteRangeSliceBoundariesAndHeadHeaders() async throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "progressive-h264-aac", withExtension: "ts"))
        let original = try Data(contentsOf: file)
        let prefixPad = Data(repeating: 0x00, count: 188)
        let mapSlice = Data(original.prefix(188 * 2))
        let fullMapBody = prefixPad + mapSlice
        let segment = Data(original.dropFirst(188 * 2))
        let manifest = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MAP:URI=\"map\",BYTERANGE=\"\(mapSlice.count)@188\"\n#EXTINF:4,\nsegment\n#EXT-X-ENDLIST\n"
        let origin = try NativeHLSHTTPFixture(resources: [
            "/media": .init(data: Data(manifest.utf8), contentType: "application/vnd.apple.mpegurl"),
            "/map": .init(data: fullMapBody, contentType: "application/octet-stream"),
            "/segment": .init(data: segment, contentType: "video/mp2t")
        ])
        let context = try sourceContext(url: origin.url("media"))
        let resolver = URLSessionPlaybackSourceResolver()
        var proxy: HLSProxySession?
        let client = URLSession(configuration: .ephemeral)
        var failure: (any Error)?
        do {
            let sourceCharge = try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.sourceRetention)
            let source = try await resolver.resolve(context, reason: .initial)
            let factsCharge = try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention)
            let facts = try await HLSCompatibilityProbe().inspect(source, retainingFacts: factsCharge)
            let owner = try XCTUnwrap(context.owner)
            let plan = HLSPlaybackPlan(owner: owner, resolutionGeneration: source.generation, transport: .proxy,
                video: .source, audio: .source, selectedServiceURL: nil, formatFingerprint: facts.formatFingerprint)
            let owned = HLSOwnedSourcePlan(source: source, facts: facts, plan: plan, resolver: resolver,
                sourceCharge: sourceCharge, factsCharge: factsCharge)
            let live = try await HLSByteProxy.start(source: source,
                lifecycle: .init(backendIdentity: owner.backendIdentity, outputNonce: owner.outputLifecycleNonce),
                resolver: resolver, sourceRetention: sourceCharge, manifestAuthority: owned.makeProxyManifestAuthority())
            proxy = live

            let doc = try await fetchPlaylist(client, url: live.itemURL)
            let mapURL = try XCTUnwrap(doc.segments.first?.initialization?.url)

            // 1. Sub-range strictly inside admitted [188, 188 + mapSlice.count) succeeds with 206.
            var subReq = URLRequest(url: mapURL)
            subReq.setValue("bytes=200-219", forHTTPHeaderField: "Range")
            let subRes = try await client.data(for: subReq)
            let subHTTP = try XCTUnwrap(subRes.1 as? HTTPURLResponse)
            XCTAssertEqual(subHTTP.statusCode, 206)
            XCTAssertEqual(subHTTP.value(forHTTPHeaderField: "Content-Range"), "bytes 200-219/\(fullMapBody.count)")
            XCTAssertEqual(subRes.0, mapSlice.subdata(in: 12..<32))

            // 2. Range outside admitted offset (< 188) is rejected with 502.
            var belowReq = URLRequest(url: mapURL)
            belowReq.setValue("bytes=0-10", forHTTPHeaderField: "Range")
            let belowRes = try await client.data(for: belowReq)
            XCTAssertEqual((belowRes.1 as? HTTPURLResponse)?.statusCode, 502)

            // 3. Unsatisfied range past total length returns 416.
            var oobReq = URLRequest(url: mapURL)
            oobReq.setValue("bytes=\(fullMapBody.count)-", forHTTPHeaderField: "Range")
            let oobRes = try await client.data(for: oobReq)
            let oobHTTP = try XCTUnwrap(oobRes.1 as? HTTPURLResponse)
            XCTAssertEqual(oobHTTP.statusCode, 416)
            XCTAssertEqual(oobHTTP.value(forHTTPHeaderField: "Content-Range"), "bytes */\(fullMapBody.count)")

            // 4. GET without Range on ranged protectedBody is rejected with 502; HEAD without Range returns 200 + total Content-Length.
            let unRangedGet = try await client.data(from: mapURL)
            XCTAssertEqual((unRangedGet.1 as? HTTPURLResponse)?.statusCode, 502)

            var headReq = URLRequest(url: mapURL); headReq.httpMethod = "HEAD"
            let headRes = try await client.data(for: headReq)
            let headHTTP = try XCTUnwrap(headRes.1 as? HTTPURLResponse)
            XCTAssertEqual(headHTTP.statusCode, 200)
            XCTAssertTrue(headRes.0.isEmpty)
            XCTAssertEqual(headHTTP.value(forHTTPHeaderField: "Content-Length"), String(fullMapBody.count))
        } catch { failure = error }
        await resolver.invalidate()
        if let proxy { let joined = await proxy.retire(); XCTAssertTrue(joined) }
        client.invalidateAndCancel()
        await origin.close()
        if let failure { throw failure }
    }

    private func fetchPlaylist(_ client: URLSession, url: URL) async throws -> HLSManifestGraph.Document {
        let response = try await client.data(from: url)
        guard (response.1 as? HTTPURLResponse)?.statusCode == 200 else { throw HLSSourceError.network }
        return try XCTUnwrap(HLSManifestGraph.parse(data: response.0, responseURL: url).document(for: url))
    }

    private func readResource(_ client: URLSession, resource: HLSManifestGraph.Resource) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: resource.url)
        if let range = resource.range { request.setValue("bytes=\(range.offset)-\(range.offset + range.length - 1)", forHTTPHeaderField: "Range") }
        let response = try await client.data(for: request)
        return (response.0, try XCTUnwrap(response.1 as? HTTPURLResponse))
    }

    private func encryptAES128(_ data: Data, key: Data, iv: Data) throws -> Data {
        var result = Data(count: data.count + kCCBlockSizeAES128), count = 0
        let status = result.withUnsafeMutableBytes { output in data.withUnsafeBytes { input in key.withUnsafeBytes { key in iv.withUnsafeBytes { iv in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                key.baseAddress, key.count, iv.baseAddress, input.baseAddress, input.count, output.baseAddress, output.count, &count)
        } } } }
        guard status == kCCSuccess else { throw HLSSourceError.unsupportedMedia }
        result.removeSubrange(count..<result.count); return result
    }
}

private final class OwnedProxyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false, enteredValue = false
    private var continuation: CheckedContinuation<Void, Never>?
    var entered: Bool { lock.withLock { enteredValue } }
    func wait() async {
        await withCheckedContinuation { pending in
            let immediate = lock.withLock { () -> Bool in
                enteredValue = true
                if open { return true }
                precondition(continuation == nil); continuation = pending; return false
            }
            if immediate { pending.resume() }
        }
    }
    func release() {
        let pending = lock.withLock { open = true; defer { continuation = nil }; return continuation }
        pending?.resume()
    }
}

private final class OwnedProxyFailureRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [HLSSourceError] = []
    var values: [HLSSourceError] { lock.withLock { stored } }
    func record(_ error: HLSSourceError) { lock.withLock { stored.append(error) } }
}

private final class OwnedProxyFixture: @unchecked Sendable {
    let transport: RotatingOwnedProxyTransport
    let resolver: URLSessionPlaybackSourceResolver
    let proxy: HLSProxySession
    private let client: URLSession
    private let owned: HLSOwnedSourcePlan
    var gates: [OwnedProxyGate] = []
    var reads: [Task<(Data, HTTPURLResponse), any Error>] = []
    private init(transport: RotatingOwnedProxyTransport, resolver: URLSessionPlaybackSourceResolver,
                 proxy: HLSProxySession, owned: HLSOwnedSourcePlan) {
        self.transport = transport; self.resolver = resolver; self.proxy = proxy; self.owned = owned
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5; configuration.timeoutIntervalForResource = 10
        client = URLSession(configuration: configuration)
    }
    static func withFixture(generated: Bool = false, failure: @escaping @Sendable (HLSSourceError) -> Void = { _ in },
                            _ body: (OwnedProxyFixture) async throws -> Void) async throws {
        let transport = RotatingOwnedProxyTransport()
        let resolver = URLSessionPlaybackSourceResolver(transport: transport)
        let context = try sourceContext(url: RotatingOwnedProxyTransport.root, attributes: ["Authorization": "fixture credential"])
        let source = try await resolver.resolve(context, reason: .initial)
        let sourceCharge = try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.sourceRetention)
        let factsCharge = try HLSApplicationLifetimeCharge(bytes: HLSPreflightMemoryLimits.factsRetention)
        guard case let .hls(graph) = source.topology else { throw HLSSourceError.unsupportedMedia }
        let facts = HLSCompatibilityFacts(source: source, media: graph.orderedDocuments.filter { $0.kind == .media }.map {
            HLSMediaFacts(url: $0.responseURL, container: $0.responseURL.path == "/subtitle" ? .webVTT : .mpegTS,
                video: nil, audio: [], hasUnsupportedTracks: false)
        }, complete: true, inspectedBytes: 0)
        let owner = try XCTUnwrap(context.owner)
        let plan = HLSPlaybackPlan(owner: owner, resolutionGeneration: source.generation, transport: generated ? .generated : .proxy,
            video: generated ? .remux : .source, audio: .source,
            selectedServiceURL: generated ? graph.document(for: graph.rootURL)?.variants.first?.url : nil, formatFingerprint: facts.formatFingerprint)
        let owned = HLSOwnedSourcePlan(source: source, facts: facts, plan: plan, resolver: resolver,
            sourceCharge: sourceCharge, factsCharge: factsCharge)
        let lifecycle = OutputLifecycleEpoch(backendIdentity: owner.backendIdentity, outputNonce: owner.outputLifecycleNonce)
        let proxy = try await HLSByteProxy.start(source: source, lifecycle: lifecycle, resolver: resolver,
            sourceRetention: sourceCharge, manifestAuthority: owned.makeProxyManifestAuthority(), useGeneratedSelectedService: generated,
            manifestTransport: transport, failure: failure)
        let fixture = OwnedProxyFixture(transport: transport, resolver: resolver, proxy: proxy, owned: owned)
        var failure: (any Error)?
        do { try await body(fixture) } catch { failure = error }
        fixture.gates.forEach { $0.release() }
        fixture.reads.forEach { $0.cancel() }
        for read in fixture.reads { _ = await read.result }
        await resolver.invalidate()
        let joined = await proxy.retire()
        fixture.client.invalidateAndCancel()
        XCTAssertTrue(joined)
        XCTAssertEqual(proxy.admissionUsage.connections, 0)
        XCTAssertEqual(proxy.admissionUsage.transfers, 0)
        XCTAssertEqual(proxy.admissionUsage.bytes, 128 * 1_024)
        if let failure { throw failure }
    }
    func read(_ url: URL, method: String = "GET", range: String? = nil) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url); request.httpMethod = method
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        let result = try await client.data(for: request)
        return (result.0, try XCTUnwrap(result.1 as? HTTPURLResponse))
    }
    func document(_ url: URL) async throws -> HLSManifestGraph.Document {
        let result = try await read(url)
        guard result.1.statusCode == 200 else { throw HLSSourceError.httpStatus(result.1.statusCode) }
        return try XCTUnwrap(HLSManifestGraph.parse(data: result.0, responseURL: url).document(for: url))
    }
    func spawnRead(_ url: URL) -> Task<(Data, HTTPURLResponse), any Error> {
        let task = Task { try await self.read(url) }; reads.append(task); return task
    }
    func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard condition() else { throw HLSSourceError.deadline }
    }
}

private actor RotatingOwnedProxyTransport: HLSResourceTransport {
    static let root = URL(string: "https://signed-fixture.invalid/master")!
    private(set) var masterCalls = 0, keyCalls = 0
    private var childCalls = 0
    private var keyByte: UInt8 = 0x11
    private var masterGate: OwnedProxyGate?
    private var boundary: Bool?
    private(set) var observedHeaderOrigins: [(String, String?)] = []
    func setKey(_ byte: UInt8) { keyByte = byte }
    func holdNextMaster(_ gate: OwnedProxyGate) { masterGate = gate }
    func insertBoundary(rewritingHistory: Bool) { boundary = rewritingHistory }
    func fetch(_ request: HLSResourceRequest) async throws -> HLSResourceResponse {
        if observedHeaderOrigins.count < 16 {
            observedHeaderOrigins.append((request.url.host ?? "", request.headers.fields(for: request.url)["Authorization"]))
        }
        if request.url.path == "/key" {
            keyCalls += 1
            return .init(responseURL: request.url, data: Data(repeating: keyByte, count: 16))
        }
        let text: String
        if request.url.path == "/master" {
            masterCalls += 1
            let signature = masterCalls
            let gate = masterGate; masterGate = nil
            await gate?.wait()
            text = "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",NAME=\"Main\",DEFAULT=YES,URI=\"https://other-fixture.invalid/audio?signature=\(signature)\"\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"text\",NAME=\"English\",LANGUAGE=\"en\",URI=\"subtitle?signature=\(signature)\"\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO=\"audio\",SUBTITLES=\"text\"\nvideo?signature=\(signature)\n"
        } else {
            childCalls += 1
            let key = request.url.path == "/subtitle" ? "" : "#EXT-X-KEY:METHOD=AES-128,URI=\"https://signed-fixture.invalid/key\",IV=0x00000000000000000000000000000001\n"
            let before = boundary == true ? "#EXT-X-DISCONTINUITY\n" : ""
            let after = boundary == nil ? "" : "#EXT-X-DISCONTINUITY\n#EXTINF:2,\nnext.ts\n"
            text = "#EXTM3U\n#EXT-X-TARGETDURATION:2\n\(key)\(before)#EXTINF:2,\npart?signature=\(childCalls)\n\(after)"
        }
        guard text.utf8.count <= request.maximumBytes else { throw HLSSourceError.byteLimit }
        return .init(responseURL: request.url, data: Data(text.utf8))
    }
}
