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

final class LoopbackRequestParserAndAuthTests: LoopbackHTTPServerTestCase {
    func testResourcePathFailurePreservesPublicationErrorTypeAndReason() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let invalidKey = HLSResourceKey(itemGeneration: 19, mediaEpoch: 1,
            participantID: UInt64.max, logicalSequence: 1, kind: .media)
        XCTAssertThrowsError(try fixture.server.path(for: invalidKey)) { error in
            let description = String(reflecting: error)
            XCTAssertTrue(description.contains("HLSPublicationFailure"), description)
            XCTAssertTrue(description.contains("identityMismatch"), description)
        }
    }

    func testSessionTokenIsSystemSignedPerSessionAndHasCanonicalLowercaseHex() async throws {
        let first = try await Task20HTTPFixture.start()
        let second = try await Task20HTTPFixture.start()
        defer { first.shutdown(); second.shutdown() }
        for token in [first.token, second.token] {
            XCTAssertEqual(token.utf8.count, 32)
            XCTAssertTrue(token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) })
        }
        XCTAssertNotEqual(first.token, second.token)
        XCTAssertNotEqual(first.server.sessionCapabilityIdentity,
                          second.server.sessionCapabilityIdentity)
    }

    func testProductionFactoryRejectsRawTokenStoreEvenWhenEveryVisibleTokenMatches() async throws {
        do {
            _ = try await LoopbackHTTPSessionFactory().startPreparingAsynchronously(
                itemGeneration: 19, now: { 0 }, logger: { _ in }, responseFailure: { _, _ in }
            ) { capability in
                let harness = try await Task19Harness(token: capability.value)
                try await harness.initial()
                var declaration = try Task19.declaration()
                declaration.token = capability.value
                return LoopbackPreparedPublication(store: harness.store, declaration: declaration,
                    snapshot: try XCTUnwrap(harness.publisher.visible))
            }
            XCTFail("相同裸 token 不能伪造系统签发的 session capability")
        } catch {
            XCTAssertEqual(error as? LoopbackHTTPServerError, .invalidConfiguration)
        }
    }

    func testSystemCSPRNGFailureShortReadAndProbeCancellationFailBeforeVisibility() async throws {
        try await LoopbackHTTPTestingCapability.withCapability { capability in
            for fault in [LoopbackHTTPTestingConfiguration.EntropyFault.failure,
                          .shortRead] {
                let prepared = LockedInts()
                let configuration = LoopbackHTTPTestingConfiguration(
                    capability: capability, entropyFault: fault)
                do {
                    _ = try await LoopbackHTTPSessionFactory(testing: configuration).startPreparingAsynchronously(
                        itemGeneration: 19, now: { 0 }, logger: { _ in },
                        responseFailure: { _, _ in }
                    ) { token in
                        prepared.append(1)
                        let harness = try await Task19Harness(loopbackSession: token)
                        try await harness.initial()
                        var declaration = try Task19.declaration()
                        declaration.token = token.value
                        return LoopbackPreparedPublication(store: harness.store,
                            declaration: declaration,
                            snapshot: try XCTUnwrap(harness.publisher.visible))
                    }
                    XCTFail("系统随机失败或短读不能进入 prepare")
                } catch {
                    XCTAssertEqual(error as? LoopbackHTTPServerError, .randomnessUnavailable)
                }
                XCTAssertTrue(prepared.values.isEmpty)
            }

            let storeBox = LockedHarness()
            let configuration = LoopbackHTTPTestingConfiguration(
                capability: capability, cancelAfterStartupProbeAccepted: true)
            do {
                _ = try await LoopbackHTTPSessionFactory(testing: configuration).startPreparingAsynchronously(
                    itemGeneration: 19, now: { 0 }, logger: { _ in },
                    responseFailure: { _, _ in }
                ) { token in
                    let harness = try await Task19Harness(loopbackSession: token)
                    try await harness.initial()
                    storeBox.value = harness
                    var declaration = try Task19.declaration()
                    declaration.token = token.value
                    return LoopbackPreparedPublication(store: harness.store,
                        declaration: declaration,
                        snapshot: try XCTUnwrap(harness.publisher.visible))
                }
                XCTFail("probe accepted 与 connectionReady 之间的取消必须结束 continuation")
            } catch {
                XCTAssertTrue(error is CancellationError
                    || error as? LoopbackHTTPServerError == .transportUnavailable)
            }
            XCTAssertTrue(try XCTUnwrap(storeBox.value).store.isClosed)
        }
    }

    func testIncrementalParserEnforcesLineHeaderFieldAndPipeliningBounds() throws {
        var parser = LoopbackRequestParser()
        XCTAssertNil(try parser.append(Data("GET /v1/a/1/video/index.m3u8 HTTP/1.1\r\nHo".utf8)))
        let request = try XCTUnwrap(parser.append(Data("st: 127.0.0.1:1234\r\nContent-Length: 0\r\n\r\n".utf8)))
        XCTAssertEqual(request.method, .get)
        XCTAssertEqual(request.target, "/v1/a/1/video/index.m3u8")
        XCTAssertEqual(request.values(forHeader: "host"), ["127.0.0.1:1234"])

        let tooLongLine = "GET /" + String(repeating: "a", count: 4_096) + " HTTP/1.1\r\nHost: x\r\n\r\n"
        XCTAssertThrowsError(try LoopbackRequestParser.parseComplete(Data(tooLongLine.utf8))) {
            XCTAssertEqual($0 as? LoopbackRequestError, .requestLineTooLarge)
        }
        let tooMany = "GET / HTTP/1.1\r\n" + (0..<33).map { "X-\($0): y\r\n" }.joined() + "\r\n"
        XCTAssertThrowsError(try LoopbackRequestParser.parseComplete(Data(tooMany.utf8))) {
            XCTAssertEqual($0 as? LoopbackRequestError, .tooManyHeaderFields)
        }
        XCTAssertThrowsError(try LoopbackRequestParser.parseComplete(
            Data(repeating: 65, count: 16_385)
        )) { XCTAssertEqual($0 as? LoopbackRequestError, .headerTooLarge) }
        XCTAssertThrowsError(try LoopbackRequestParser.parseComplete(
            Data("GET / HTTP/1.1\r\nHost: x\r\n\r\nGET /two HTTP/1.1\r\nHost: x\r\n\r\n".utf8)
        )) { XCTAssertEqual($0 as? LoopbackRequestError, .pipelinedBytes) }
    }

    func testParserRejectsEveryRequestBodyAndSmugglingShapeBeforeAuthorization() {
        let badHeaders = [
            "Transfer-Encoding: chunked",
            "transfer-encoding: identity",
            "Content-Length: 1",
            "Content-Length: -1",
            "Content-Length: +0",
            "Content-Length: 00",
            "Content-Length: 0x0",
            "Content-Length: 18446744073709551616",
            "Content-Length: 0\r\nContent-Length: 0",
            "Content-Length: 0, 0",
            "Transfer-Encoding: chunked\r\nContent-Length: 0",
            "X-A: one\r\n two",
            "X-A: one\r\n\ttwo",
        ]
        for fields in badHeaders {
            let bytes = Data("GET /never-authorized HTTP/1.1\r\nHost: x\r\n\(fields)\r\n\r\n".utf8)
            XCTAssertThrowsError(try LoopbackRequestParser.parseComplete(bytes), fields) { error in
                guard let actual = error as? LoopbackRequestError else { return XCTFail("错误类型不符：\(error)") }
                XCTAssertTrue([.invalidSyntax, .requestBodyForbidden, .transferEncodingForbidden,
                               .duplicateContentLength, .obsoleteLineFolding].contains(actual))
            }
        }
    }

    func testOversizedHeaderReturns431ClosesAndNeverAcquiresAResourceLease() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let snapshot = try XCTUnwrap(fixture.task19.publisher.visible?.media[1])
        let key = try XCTUnwrap(snapshot.resources.first)
        let path = try fixture.server.path(for: key)
        let before = fixture.task19.store.usage
        let oversized = "X-Oversized: " + String(repeating: "a", count: 16_385)
        let reply = try rawRequest(port: fixture.server.port, target: path,
                                   rawAdditionalHeaders: oversized)
        XCTAssertEqual(reply.status, 431)
        XCTAssertEqual(reply.headers["connection"], "close")
        XCTAssertEqual(fixture.task19.store.usage.responseBackingBytes, before.responseBackingBytes)
        XCTAssertEqual(fixture.task19.store.usage.distinctResponseBackings, before.distinctResponseBackings)
    }

    func testGzipQValuesMergeAcrossFieldsAndHEADMatchesGETRepresentation() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let raw = try rawRequest(port: fixture.server.port, target: fixture.server.masterPath,
            rawAdditionalHeaders: "Accept-Encoding: gzip;q=0\r\nAccept-Encoding: br;q=1")
        XCTAssertEqual(raw.status, 200)
        XCTAssertNil(raw.headers["content-encoding"])
        let gzip = try rawRequest(port: fixture.server.port, target: fixture.server.masterPath,
            rawAdditionalHeaders: "Accept-Encoding: br;q=1\r\nAccept-Encoding: gzip;q=0.25")
        XCTAssertEqual(gzip.headers["content-encoding"], "gzip")
        let head = try rawRequest(port: fixture.server.port, method: "HEAD", target: fixture.server.masterPath,
            rawAdditionalHeaders: "Accept-Encoding: gzip;q=0")
        XCTAssertEqual(head.status, raw.status)
        XCTAssertEqual(head.headers["content-length"], raw.headers["content-length"])
        XCTAssertEqual(head.headers["etag"], raw.headers["etag"])
        XCTAssertNil(head.headers["content-encoding"])
        XCTAssertTrue(head.body.isEmpty)

        let malformed = try rawRequest(port: fixture.server.port, target: fixture.server.masterPath,
            headers: ["Accept-Encoding": "gzip;q=wat"])
        XCTAssertNil(malformed.headers["content-encoding"], "畸形 qvalue 必须安全回退 raw")
        for invalid in ["gzip;q=.5", "gzip;q=1.0000", "gzip;q=0;q=1",
                        "gzip;q=0, gzip;q=1", "gzip;q=0.1234"] {
            let reply = try rawRequest(port: fixture.server.port, target: fixture.server.masterPath,
                headers: ["Accept-Encoding": invalid])
            XCTAssertNil(reply.headers["content-encoding"], "非法或重复 qvalue 必须整体安全回退 raw：\(invalid)")
            let head = try rawRequest(port: fixture.server.port, method: "HEAD",
                target: fixture.server.masterPath, headers: ["Accept-Encoding": invalid])
            XCTAssertEqual(head.headers["etag"], reply.headers["etag"])
            XCTAssertEqual(head.headers["content-length"], reply.headers["content-length"])
            XCTAssertNil(head.headers["content-encoding"])
        }
    }

    func testEndpointValidatorRequiresIPv4LoopbackListenerLocalAndPeer() {
        let port = NWEndpoint.Port(rawValue: 9_999)!
        let loopback: NWEndpoint = .hostPort(host: .ipv4(IPv4Address("127.0.0.1")!), port: port)
        let any: NWEndpoint = .hostPort(host: .ipv4(IPv4Address("0.0.0.0")!), port: port)
        let lan: NWEndpoint = .hostPort(host: .ipv4(IPv4Address("192.0.2.1")!), port: port)
        XCTAssertTrue(LoopbackEndpointValidator.accepts(listener: loopback, local: loopback,
                                                         remote: loopback, expectedPort: port.rawValue))
        XCTAssertFalse(LoopbackEndpointValidator.accepts(listener: any, local: loopback,
                                                          remote: loopback, expectedPort: port.rawValue))
        XCTAssertFalse(LoopbackEndpointValidator.accepts(listener: loopback, local: any,
                                                          remote: loopback, expectedPort: port.rawValue))
        XCTAssertFalse(LoopbackEndpointValidator.accepts(listener: loopback, local: loopback,
                                                          remote: lan, expectedPort: port.rawValue))
        XCTAssertFalse(LoopbackEndpointValidator.accepts(listener: loopback, local: loopback,
                                                          remote: loopback, expectedPort: 10_000))
    }

    func testPresentationRangeInitializerThrowsOnOverflowAndInvalidDuration() throws {
        XCTAssertThrowsError(try FMP4PresentationRange(start: .init(value: .max, timescale: 1),
                                                        duration: Task19.time(1)))
        XCTAssertThrowsError(try FMP4PresentationRange(start: Task19.time(0),
                                                        duration: Task19.time(0)))
        let range = try FMP4PresentationRange(start: Task19.time(3), duration: Task19.time(2))
        XCTAssertEqual(range.end, Task19.time(5))
    }

    func testKernelSocketEvidenceIsIPv4LoopbackAndMatchesEveryAcceptedPeer() async throws {
        let fixture = try await Task20HTTPFixture.start()
        defer { fixture.shutdown() }
        let binding = fixture.server.socketBindingEvidence
        XCTAssertEqual(binding.family, Int32(AF_INET))
        XCTAssertEqual(binding.address, "127.0.0.1")
        XCTAssertEqual(binding.port, fixture.server.port)
        XCTAssertTrue(binding.requiredEndpointWasAudited)
        XCTAssertTrue(binding.ipv6LoopbackWasRejected)
        XCTAssertGreaterThan(binding.rejectedNonLoopbackIPv4Count, 0)
        for address in Self.nonLoopbackIPv4Addresses() {
            XCTAssertFalse(Self.canConnectIPv4(address, port: fixture.server.port),
                           "实际 listener 不得在 LAN 地址 \(address) 接受连接")
        }
        XCTAssertFalse(Self.canConnectIPv6(port: fixture.server.port),
                       "实际 listener 不得在 ::1 接受连接")
        let socket = try ConnectedSocket(port: fixture.server.port)
        let endpoints = try socket.kernelEndpoints()
        XCTAssertEqual(endpoints.peerFamily, Int32(AF_INET))
        XCTAssertEqual(endpoints.peerAddress, "127.0.0.1")
        XCTAssertEqual(endpoints.peerPort, fixture.server.port)
        XCTAssertEqual(endpoints.localFamily, Int32(AF_INET))
        XCTAssertEqual(endpoints.localAddress, "127.0.0.1")
    }

    func testFixedParserClosedAcceptAndStoreCoverageCaps() async throws {
        let fields = (0..<31).map { "X-Fixed-\($0): value-\($0)\r\n" }.joined()
        let bytes = Data(("GET /v1/a/1/video/index.m3u8 HTTP/1.1\r\n"
            + "Host: 127.0.0.1:1234\r\n" + fields + "\r\n").utf8)
        var parser = LoopbackRequestParser()
        let split = bytes.count / 2
        XCTAssertNil(try parser.append(Data(bytes[..<split])))
        let request = try XCTUnwrap(parser.append(Data(bytes[split...])))
        XCTAssertEqual(request.target, "/v1/a/1/video/index.m3u8")
        XCTAssertEqual(request.values(forHeader: "host"), ["127.0.0.1:1234"])
        XCTAssertEqual(request.values(forHeader: "x-fixed-30"), ["value-30"])
        XCTAssertEqual(LoopbackRequestParser.fixedHeaderFieldCapacity, 32)
        XCTAssertEqual(LoopbackRequestParser.fixedStorageBytes, 16_384)

        let layout = LoopbackStorageLayout.current
        XCTAssertEqual(layout.parserWireStorageBytes, 16 * 1_024)
        XCTAssertEqual(layout.parserAllocationBytes, 16 * 1_024)
        XCTAssertEqual(layout.httpSoftTemporaryBytes, 576 * 1_024)
        XCTAssertEqual(layout.httpHardTemporaryBytes, 768 * 1_024)

        let fixture = try await Task20HTTPFixture.start()
        let snapshot = try XCTUnwrap(fixture.task19.publisher.visible)
        let timeline = try makeRealTimelineEvidence(
            fixture: fixture, snapshot: snapshot, authorityParticipantID: 2)
        let requested = try FMP4PresentationRange(start: Task19.time(0),
                                                   duration: Task19.time(1))
        for index in 0..<8 {
            let context = Self.makeCoverageContext(rendition: 1,
                nonce: UInt64(20_000 + index * 10),
                timeline: timeline.authority, selectionCapability: timeline.selection)
            _ = try fixture.task19.store.coverageReceipt(for: context, adding: requested)
        }
        XCTAssertEqual(fixture.task19.store.coverageContextCount, 8)
        let coverageCharge = fixture.task19.store.coverageApplicationChargeSnapshot
        XCTAssertTrue(coverageCharge.allReservationsRegistered)
        XCTAssertEqual(coverageCharge.reservationCount, 8)
        XCTAssertEqual(coverageCharge.distinctAllocationCount, 8)
        XCTAssertEqual(coverageCharge.chargedBytes,
                       8 * layout.coverageAccumulatorAllocationBytes)
        let ninth = Self.makeCoverageContext(rendition: 1, nonce: 21_000,
            timeline: timeline.authority, selectionCapability: timeline.selection)
        let chargeAtCoverageCap = fixture.task19.store.coverageApplicationChargeSnapshot
        XCTAssertThrowsError(try fixture.task19.store.coverageReceipt(for: ninth,
                                                                       adding: requested)) {
            XCTAssertEqual($0 as? CompletedMediaEvidenceError, .capacityExceeded)
        }
        XCTAssertEqual(fixture.task19.store.coverageContextCount, 8)
        XCTAssertEqual(fixture.task19.store.coverageApplicationChargeSnapshot,
                       chargeAtCoverageCap,
                       "store 域的第九个 context 必须在预留前拒绝")

        let ticket = fixture.server.closeAdmission()
        var sockets: [ConnectedSocket] = []
        for _ in 0..<24 {
            if let socket = try? ConnectedSocket(port: fixture.server.port) { sockets.append(socket) }
        }
        XCTAssertTrue(waitUntil { fixture.server.usage.maximumConnections >= 16 })
        XCTAssertEqual(fixture.server.usage.maximumConnections, 16,
                       "closed accept 仍须经过相同的 16-connection hard gate")
        XCTAssertLessThanOrEqual(fixture.server.usage.connections, 16)
        XCTAssertLessThanOrEqual(fixture.server.usage.maximumParserAndStagingBytes,
                                 layout.httpHardTemporaryBytes)
        sockets.forEach { $0.reset() }
        sockets.removeAll()
        XCTAssertTrue(waitUntil { fixture.server.usage.connections == 0 })
        try fixture.server.drain(cleanupTicket: ticket)
        try fixture.server.retire(cleanupTicket: ticket)
    }

    func testStartupAcceptsValidLoopbackWhenNoLANIPv4Exists() async throws {
        try await LoopbackHTTPTestingCapability.withCapability { capability in
            let configuration = LoopbackHTTPTestingConfiguration(capability: capability,
                nonLoopbackIPv4AddressesOverride: [])
            let fixture = try await Task20HTTPFixture.start(testing: configuration)
            defer { fixture.shutdown() }
            let evidence = fixture.server.socketBindingEvidence
            XCTAssertEqual(evidence.family, Int32(AF_INET))
            XCTAssertEqual(evidence.address, "127.0.0.1")
            XCTAssertEqual(evidence.port, fixture.server.port)
            XCTAssertTrue(evidence.requiredEndpointWasAudited)
            XCTAssertTrue(evidence.ipv6LoopbackWasRejected)
            XCTAssertEqual(evidence.rejectedNonLoopbackIPv4Count, 0,
                           "没有 LAN IPv4 是合法环境，不是 listener 绑定失败")
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                                          target: fixture.server.masterPath).status, 200)
        }
    }

    func testPrivateEntropyReaderAndProductionAdmissionBoundaries() async throws {
        try await LoopbackHTTPTestingCapability.withCapability { capability in
            for (fault, produced) in [
                (LoopbackHTTPTestingConfiguration.EntropyFault.failure, 0),
                (.shortRead, 15),
            ] {
                let trace = LoopbackEntropyReadTrace()
                let prepared = LockedInts()
                let configuration = LoopbackHTTPTestingConfiguration(capability: capability,
                    entropyFault: fault, entropyReadTrace: trace)
                do {
                    _ = try await LoopbackHTTPSessionFactory(testing: configuration).startPreparingAsynchronously(
                        itemGeneration: 19, now: { 0 }, logger: { _ in },
                        responseFailure: { _, _ in }
                    ) { token in
                        prepared.append(1)
                        let harness = try await Task19Harness(loopbackSession: token)
                        try await harness.initial()
                        var declaration = try Task19.declaration()
                        declaration.token = token.value
                        return LoopbackPreparedPublication(store: harness.store,
                            declaration: declaration,
                            snapshot: try XCTUnwrap(harness.publisher.visible))
                    }
                    XCTFail("私有系统熵读取失败或短读不得签发 token")
                } catch {
                    XCTAssertEqual(error as? LoopbackHTTPServerError, .randomnessUnavailable)
                }
                XCTAssertEqual(trace.attemptCount, 1)
                XCTAssertEqual(trace.lastRequestedByteCount, 16)
                XCTAssertEqual(trace.lastProducedByteCount, produced)
                XCTAssertTrue(prepared.values.isEmpty)
            }

            let soft = HLSDeliveryApplicationChargeLedger.documentedApplicationSoftBytes
            let hard = HLSDeliveryApplicationChargeLedger.documentedApplicationHardBytes
            let softLedger = HLSDeliveryApplicationChargeLedger()
            let softReservation = try softLedger.reserve(allocationIdentity: UUID(),
                                                         bytes: soft - 1)
            XCTAssertFalse(softLedger.shouldBackpressure)
            let softEdge = try softLedger.reserve(allocationIdentity: UUID(), bytes: 1)
            XCTAssertTrue(softLedger.shouldBackpressure)
            softLedger.release(softEdge)
            softLedger.release(softReservation)

            let hardLedger = HLSDeliveryApplicationChargeLedger()
            let atHard = try hardLedger.reserve(allocationIdentity: UUID(), bytes: hard)
            XCTAssertEqual(hardLedger.chargedBytes, hard)
            XCTAssertThrowsError(try hardLedger.reserve(allocationIdentity: UUID(), bytes: 1)) {
                XCTAssertEqual($0 as? LoopbackHTTPReservationError, .hardCapacityExceeded)
            }
            XCTAssertEqual(hardLedger.chargedBytes, hard)
            hardLedger.release(atHard)

            let sharedLedger = HLSDeliveryApplicationChargeLedger()
            let firstServer = LoopbackHTTPReservationLedger(applicationLedger: sharedLedger,
                                                             testing: capability)
            let secondServer = LoopbackHTTPReservationLedger(applicationLedger: sharedLedger,
                                                              testing: capability)
            let sharedIdentity = SealedMediaBackingIdentity(rawValue: UUID())
            let storeOwnership = try sharedLedger.reserve(
                allocationIdentity: sharedIdentity.rawValue, bytes: 64 * 1_048_576)
            let firstHTTP = try XCTUnwrap(firstServer.reserve(identity: sharedIdentity,
                                                              bytes: 64 * 1_048_576))
            XCTAssertEqual(sharedLedger.chargedBytes, 64 * 1_048_576,
                           "sealed→HTTP 同 backing 跨层引用不得重复计费")
            sharedLedger.release(storeOwnership)
            XCTAssertEqual(sharedLedger.chargedBytes, 64 * 1_048_576,
                           "ownership transfer 中间不得把仍存活的 HTTP lease 清零")
            let secondIdentity = SealedMediaBackingIdentity(rawValue: UUID())
            let secondHTTP = try XCTUnwrap(secondServer.reserve(identity: secondIdentity,
                bytes: 64 * 1_048_576))
            XCTAssertEqual(sharedLedger.chargedBytes, 128 * 1_048_576,
                           "多个 server 必须聚合到同一 Task20 HLS delivery ledger")
            firstServer.release(firstHTTP)
            secondServer.release(secondHTTP)
            XCTAssertEqual(sharedLedger.chargedBytes, 0)

            for bytes in [128 * 1_048_576 - 1, 128 * 1_048_576] {
                let ledger = LoopbackHTTPReservationLedger(
                    applicationLedger: HLSDeliveryApplicationChargeLedger(),
                    testing: capability)
                let reservation = try XCTUnwrap(ledger.reserve(
                    identity: .init(rawValue: UUID()), bytes: bytes))
                XCTAssertEqual(ledger.usage.distinctBackingBytes, bytes)
                ledger.release(reservation)
            }
            let hardBackingLedger = LoopbackHTTPReservationLedger(
                applicationLedger: HLSDeliveryApplicationChargeLedger(), testing: capability)
            XCTAssertThrowsError(try hardBackingLedger.reserve(
                identity: .init(rawValue: UUID()), bytes: 128 * 1_048_576 + 1)) {
                XCTAssertEqual($0 as? LoopbackHTTPReservationError, .hardCapacityExceeded)
            }

            let configuration = LoopbackHTTPTestingConfiguration(capability: capability,
                permitsSoftCapacitySaturation: true, pauseBeforeBodySend: true)
            let fixture = try await Task20HTTPFixture.start(testing: configuration)
            let key = try XCTUnwrap(fixture.task19.publisher.visible?.media[1]?.resources.first)
            let path = try fixture.server.path(for: key)
            var sockets: [ConnectedSocket] = []
            for _ in 0..<9 {
                let socket = try ConnectedSocket(port: fixture.server.port)
                try socket.sendOnly("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(fixture.server.port)\r\nConnection: close\r\n\r\n")
                sockets.append(socket)
            }
            XCTAssertTrue(waitUntil { fixture.server.usage.maximumActiveResponses >= 8 })
            XCTAssertEqual(fixture.server.usage.maximumActiveResponses, 8)
            XCTAssertLessThanOrEqual(fixture.server.usage.activeResponses, 8)
            fixture.server.resumePausedBodySends(testing: capability)
            sockets.forEach { $0.reset() }
            XCTAssertTrue(waitUntil { fixture.server.usage.activeResponses == 0 })
            fixture.shutdown()
        }
    }
}
