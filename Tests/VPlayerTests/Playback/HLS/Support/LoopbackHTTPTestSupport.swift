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

class LoopbackHTTPServerTestCase: XCTestCase {
    final func checkStartupCancellationJoinsOwnedTails(holdBeforeStart: Bool, cancelBeforeHandoff: Bool) async throws {
        try await LoopbackHTTPTestingCapability.withCapability { capability in
            let baseline = HLSDeliveryApplicationChargeLedger.shared.chargedBytes
            let gate = LoopbackStartupTailTestGate(holdBeforeStart: holdBeforeStart)
            let hooks = LoopbackHTTPStartupTestHooks(capability: capability,
                beforeProbeStart: { server, probe, start in gate.install(server: server, probe: probe, start: start) },
                beforeProbeTerminalTail: { finish in finish() },
                listenerTerminal: { gate.listenerTerminated() },
                beforeStartupConnectionTerminalTail: { finish in gate.installTerminalTail(finish) },
                probeStarted: { gate.probeStarted() })
            let finished = LockedInts()
            var startup: Task<Task20HTTPFixture, any Error>? = Task {
                defer { finished.append(1) }
                return try await LoopbackHTTPStartupTestHooks.$current.withValue(hooks) {
                    try await Task20HTTPFixture.start()
                }
            }
            defer { gate.releaseAll(); startup?.cancel() }
            let entered = await startupCondition {
                holdBeforeStart ? gate.hasDeferredStart : gate.hasDeferredTerminalTail && gate.probeDidStart
            }
            XCTAssertTrue(entered, "Wait at the actual owned Network.framework startup boundary")
            if cancelBeforeHandoff {
                startup?.cancel()
                let listenerStopped = await startupCondition { gate.listenerDidTerminate }
                XCTAssertTrue(listenerStopped, "The listener must report its real canceled callback")
            }
            XCTAssertTrue(finished.values.isEmpty,
                "Startup cannot return while the original probe start/server-side terminal tail is held")
            XCTAssertTrue(gate.serverAlive)
            if !holdBeforeStart {
                XCTAssertGreaterThan(gate.serverConnectionCount, 0)
                XCTAssertGreaterThanOrEqual(gate.retainedParserBytes, LoopbackStorageLayout.current.parserAllocationBytes,
                    "The actual accepted peer still owns its parser allocation until its terminal marker exits")
            }
            XCTAssertGreaterThan(HLSDeliveryApplicationChargeLedger.shared.chargedBytes, baseline,
                "The original server's aliases still own their real ledger charges")
            gate.releaseAll()
            do {
                if let fixture = try await startup?.value {
                    if !cancelBeforeHandoff {
                        XCTAssertEqual(try rawRequest(port: fixture.server.port, method: "HEAD",
                            target: fixture.server.masterPath).status, 200)
                    }
                    fixture.shutdown()
                    if cancelBeforeHandoff { XCTFail("Cancellation before handoff cannot return a usable server") }
                }
            } catch {
                XCTAssertTrue(cancelBeforeHandoff && error is CancellationError, "\(error)")
            }
            startup = nil
            let released = await startupCondition {
                !gate.serverAlive && !gate.probeAlive
                    && HLSDeliveryApplicationChargeLedger.shared.chargedBytes <= baseline
            }
            XCTAssertTrue(released, "Only physical owner/callback release may restore the ledger")

            var successor: Task20HTTPFixture? = try await Task20HTTPFixture.start()
            let next = try XCTUnwrap(successor)
            XCTAssertEqual(try rawRequest(port: next.server.port, method: "HEAD",
                target: next.server.masterPath).status, 200)
            next.shutdown()
            successor = nil
        }
    }

    @nonobjc final func startupCondition(_ predicate: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !predicate(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return predicate()
    }

    enum CrossHistoryDelayedResponse {
        case playlist
        case resource
    }

    final func assertOldSendSuccessCannotWriteSuccessorHistoryDomain(
        _ response: CrossHistoryDelayedResponse
    ) async throws {
        try await LoopbackHTTPTestingCapability.withCapability { testingCapability in
            let configuration = LoopbackHTTPTestingConfiguration(
                capability: testingCapability, pauseBeforeBodySend: true)
            let fixture = try await Task20HTTPFixture.start(testing: configuration)
            var first: LoopbackAVPlayerPreparationEvidenceSource? = try .make(
                server: fixture.server)
            let firstSlot = try XCTUnwrap(first).preparationOwner.slot
            var successor: LoopbackAVPlayerPreparationEvidenceSource?
            defer {
                first?.retirePreparation()
                successor?.retirePreparation()
                fixture.shutdown()
            }
            let snapshot = try XCTUnwrap(fixture.task19.publisher.visible)
            let fenceCost = fixture.server.preparationHistoryFenceStorageCost
            XCTAssertEqual(fenceCost.generationValueBytes, 8)
            XCTAssertEqual(fenceCost.responseTokenValueBytes, 24)
            let fenceCostAttachment = XCTAttachment(string:
                "historyFence server=\(fenceCost.serverAllocationBytes), incrementalServer="
                    + "\(fenceCost.incrementalServerAllocationBytes), generation="
                    + "\(fenceCost.generationValueBytes), responseToken="
                    + "\(fenceCost.responseTokenValueBytes)")
            fenceCostAttachment.lifetime = .keepAlways
            add(fenceCostAttachment)
            let audio = try XCTUnwrap(snapshot.media[2])
            let declaration = try XCTUnwrap(snapshot.participantVector.first {
                $0.participantID == 2
            }?.declaration)

            func completePaused(_ path: String) throws {
                let client = try ConnectedSocket(port: fixture.server.port)
                try client.sendOnly(
                    "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(fixture.server.port)\r\n"
                        + "Connection: close\r\n\r\n")
                XCTAssertTrue(waitUntil { fixture.server.usage.activeResponses == 1 })
                fixture.server.resumePausedBodySends(testing: testingCapability)
                XCTAssertEqual(try client.receiveReply().status, 200)
                XCTAssertTrue(waitUntil { fixture.server.usage.activeResponses == 0 })
            }

            let delayedPath: String
            switch response {
            case .playlist:
                delayedPath = try declaration.playlistURI(participantID: 2)
            case .resource:
                try completePaused(declaration.playlistURI(participantID: 2))
                delayedPath = try fixture.server.path(for:
                    XCTUnwrap(audio.resources.last))
            }

            let oldClient = try ConnectedSocket(port: fixture.server.port)
            try oldClient.sendOnly(
                "GET \(delayedPath) HTTP/1.1\r\nHost: 127.0.0.1:\(fixture.server.port)\r\n"
                    + "Connection: close\r\n\r\n")
            XCTAssertTrue(waitUntil { fixture.server.usage.activeResponses == 1 },
                          "旧响应必须已完成admission并停在body send之前")

            first?.retirePreparation()
            first = nil
            successor = try .make(server: fixture.server)
            XCTAssertEqual(try XCTUnwrap(successor).preparationOwner.slot, firstSlot,
                           "回归必须覆盖owner slot复用，slot本身不能防ABA")
            let item = AVPlayerItemInstanceIdentity(
                outputLifecycleEpoch: Task19.binding().outputLifecycleEpoch,
                itemGeneration: 19)
            _ = try LoopbackAVPlayerPreparationBundle(
                evidenceSource: try XCTUnwrap(successor), item: item,
                publicationSequence: snapshot.publicationSequence)
            let successorBaseline = fixture.server.preparationHistoryFactCounts
            XCTAssertEqual(successorBaseline.playlists, 0)
            XCTAssertEqual(successorBaseline.resources, 0)
            XCTAssertEqual(successorBaseline.selections, 0)

            fixture.server.resumePausedBodySends(testing: testingCapability)
            XCTAssertEqual(try oldClient.receiveReply().status, 200,
                           "history退役不改变已经admit的通用HTTP成功与lease释放")
            XCTAssertTrue(waitUntil { fixture.server.usage.activeResponses == 0 })
            let after = fixture.server.preparationHistoryFactCounts
            XCTAssertEqual(after.authorities, successorBaseline.authorities,
                           "旧playlist完成不可扩充同server后继authority history")
            XCTAssertEqual(after.participants, successorBaseline.participants,
                           "旧playlist完成不可改写同server后继participant history")
            XCTAssertEqual(after.playlists, 0,
                           "旧playlist完成不可写入同server后继history")
            XCTAssertEqual(after.resources, 0,
                           "旧resource完成不可写入同server后继history")
            XCTAssertEqual(after.selections, 0,
                           "旧audio resource完成不可为后继history签selection")
        }
    }

    struct RealTimelineEvidence {
        let authority: PlayerItemTimelineMappingAuthority
        let selection: LoopbackAudioMediaSelectionCapability
    }

    final func makeRealTimelineEvidence(
        fixture: Task20HTTPFixture,
        snapshot: HLSPublishedSnapshot,
        authorityParticipantID: UInt64,
        lifecycle: OutputLifecycleEpoch = Task19.binding().outputLifecycleEpoch
    ) throws -> RealTimelineEvidence {
        try fixture.beginPreparationHistory()
        let participant = try XCTUnwrap(snapshot.participantVector.first {
            $0.participantID == authorityParticipantID
        })
        let playlist = try XCTUnwrap(snapshot.media[authorityParticipantID])
        let playlistPath = try participant.declaration.playlistURI(
            participantID: authorityParticipantID)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
                                      target: playlistPath).status, 200)
        for key in playlist.initializationResources + playlist.resources {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: fixture.server.path(for: key)).status, 200)
        }
        let itemURL = try XCTUnwrap(URL(string: playlistPath,
                                        relativeTo: fixture.server.baseURL)?.absoluteURL)
        let publication = try consumePublication(
            fixture: fixture, itemURL: itemURL, snapshot: snapshot)
        let selection = try XCTUnwrap(publication.audioSelectionCapability)
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: lifecycle, itemGeneration: 19)
        switch try fixture.server.makePlayerItemTimelineMappingAuthority(
            endpointAuthority: nil,
            completedPublication: publication,
            itemURL: itemURL,
            item: item,
            publicationSequence: snapshot.publicationSequence,
            expectedSelection: selection) {
        case .ready(let authority):
            return .init(authority: authority, selection: selection)
        case .waitingForSelection, .invalid:
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
    }

    /// Task21 的 AAC coverage 测试以同一真实 writer→publisher→server 链签发
    /// timeline。只完成尾部连续三秒作为 selection/endpoint 证据，刻意保留前部
    /// media 给各测试验证 HEAD、206 union 与缺口，不能用另一台 server 的 authority。
    final func makeRealTimelineEvidence(
        fixture: FinalReplacementHTTPFixture,
        snapshot: HLSPublishedSnapshot,
        lifecycle: OutputLifecycleEpoch
    ) throws -> RealTimelineEvidence {
        let participantID: UInt64 = 2
        let participant = try XCTUnwrap(snapshot.participantVector.first {
            $0.participantID == participantID
        })
        let playlist = try XCTUnwrap(snapshot.media[participantID])
        let playlistPath = try participant.declaration.playlistURI(
            participantID: participantID)
        XCTAssertEqual(try rawRequest(port: fixture.server.port,
                                      target: playlistPath).status, 200)
        for key in playlist.initializationResources {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: fixture.server.path(for: key)).status, 200)
        }
        let mapping = try XCTUnwrap(snapshot.aacTimelineMappings[participantID])
        let effectiveOffset = try mapping.writtenEffectiveBase.subtracting(mapping.writtenPhysicalBase)
        let effectiveEnd = try XCTUnwrap(playlist.effectivePlaybackHorizon)
        let selectionStart = try effectiveEnd.subtracting(.init(value: 3, timescale: 1))
        var selectionKeys: [HLSResourceKey] = []
        for key in playlist.resources.reversed() {
            selectionKeys.append(key)
            let map = try XCTUnwrap(fixture.publication.store.decodeCoverageMap(for: key))
            let physicalStart = try XCTUnwrap(map.samples.first).presentationRange.start
            let start = try physicalStart.adding(effectiveOffset)
            if CMTimeCompare(start.cmTime, selectionStart.cmTime) <= 0 {
                break
            }
        }
        for key in selectionKeys.reversed() {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: fixture.server.path(for: key)).status, 200)
        }
        let capability = try XCTUnwrap(
            fixture.server.completedPublicationCapability(
                itemURL: fixture.itemURL,
                itemGeneration: fixture.itemGeneration,
                publicationSequence: snapshot.publicationSequence))
        let publication = try XCTUnwrap(
            fixture.server.consumeCompletedPublicationCapability(capability))
        let selection = try XCTUnwrap(publication.audioSelectionCapability)
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: lifecycle,
            itemGeneration: fixture.itemGeneration)
        switch try fixture.server.makePlayerItemTimelineMappingAuthority(
            endpointAuthority: fixture.publication.endpointAuthority,
            completedPublication: publication,
            itemURL: fixture.itemURL,
            item: item,
            publicationSequence: snapshot.publicationSequence,
            expectedSelection: selection) {
        case .ready(let authority):
            return .init(authority: authority, selection: selection)
        case .waitingForSelection, .invalid:
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
    }

    static func makeCoverageContext(
        rendition: UInt64,
        nonce: UInt64,
        timeline: PlayerItemTimelineMappingAuthority,
        selectionCapability: LoopbackAudioMediaSelectionCapability
    )
        -> LoopbackCoverageContext {
        let playhead = PreparedPlayheadIdentity(outputLifecycleEpoch: Task19.binding().outputLifecycleEpoch,
            itemGeneration: 19, publicationSequence: timeline.publicationSequence,
            mediaTime: timeline.effectiveSourceOrigin,
            playerItemTime: Task19.time(0),
            seekNonce: nonce, renditionSelectionSlotNonce: nonce + 1,
            audioSelectionCapability: selectionCapability,
            timelineMappingAuthority: timeline)
        let observed = ObservedRenditionSetReceipt(preparedPlayheadIdentity: playhead,
            selectionFenceRevision: nonce + 2,
            orderedRenditionIdentities: [.init(rawValue: rendition)])
        return LoopbackCoverageContext(preparedPlayheadIdentity: playhead,
            observedRenditionSetReceipt: observed,
            renditionIdentity: .init(rawValue: rendition))
    }

    final func serveFullPublication(_ snapshot: HLSPublishedSnapshot,
                                      fixture: Task20HTTPFixture,
                                      includeMaster: Bool) throws {
        if includeMaster {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                                          target: fixture.server.masterPath).status, 200)
        }
        for entry in snapshot.participantVector.sorted(by: {
            $0.participantID < $1.participantID
        }) {
            XCTAssertEqual(try rawRequest(port: fixture.server.port,
                target: entry.declaration.playlistURI(
                    participantID: entry.participantID)).status, 200)
            let playlist = try XCTUnwrap(snapshot.media[entry.participantID])
            for key in playlist.initializationResources + playlist.resources {
                XCTAssertEqual(try rawRequest(port: fixture.server.port,
                    target: fixture.server.path(for: key)).status, 200)
            }
        }
    }

    final func serveParticipant(_ participantID: UInt64,
                                  snapshot: HLSPublishedSnapshot,
                                  fixture: Task20HTTPFixture) throws {
        try serveParticipant(participantID, snapshot: snapshot,
                             server: fixture.server)
    }

    final func serveParticipant(_ participantID: UInt64,
                                  snapshot: HLSPublishedSnapshot,
                                  server: LoopbackHTTPServer) throws {
        let entry = try XCTUnwrap(snapshot.participantVector.first {
            $0.participantID == participantID
        })
        let playlist = try XCTUnwrap(snapshot.media[participantID])
        XCTAssertEqual(try rawRequest(port: server.port,
            target: entry.declaration.playlistURI(participantID: participantID)).status, 200)
        for key in playlist.initializationResources + playlist.resources {
            XCTAssertEqual(try rawRequest(port: server.port,
                target: try server.path(for: key)).status, 200)
        }
    }

    final func masterURL(for fixture: Task20HTTPFixture) throws -> URL {
        try XCTUnwrap(URL(string: fixture.server.masterPath,
                          relativeTo: fixture.server.baseURL)?.absoluteURL)
    }

    final func waitForCompletedPublication(
        server: LoopbackHTTPServer,
        itemURL: URL,
        itemGeneration: UInt64,
        publicationSequence: UInt64,
        selectedRendition: AudioRenditionIdentity? = nil
    ) -> Bool {
        let selectionReady = waitUntil {
            guard let selectedRendition else { return true }
            return server.currentAudioSelectionCapability(
                itemGeneration: itemGeneration,
                publicationSequence: publicationSequence
            )?.renditionIdentity == selectedRendition
        }
        guard selectionReady, waitUntil({ server.usage.activeResponses == 0 }),
              let basis = server.preparationPublicationBasis(
                itemURL: itemURL, itemGeneration: itemGeneration,
                publicationSequence: publicationSequence) else { return false }
        return selectedRendition == nil
            || basis.audioSelectionCapability?.renditionIdentity == selectedRendition
    }

    final func consumePublication(fixture: Task20HTTPFixture, itemURL: URL,
                                    snapshot: HLSPublishedSnapshot) throws
        -> LoopbackCompletedPublicationEvidence {
        try consumePublication(server: fixture.server, itemURL: itemURL,
                               snapshot: snapshot)
    }

    final func consumePublication(server: LoopbackHTTPServer, itemURL: URL,
                                    snapshot: HLSPublishedSnapshot) throws
        -> LoopbackCompletedPublicationEvidence {
        guard waitUntil({ server.usage.activeResponses == 0 }) else {
            throw AVPlayerItemCoordinatorFailure.operationInFlight
        }
        // active response terminal 已归零后只签发并消费一个 wrapper；不能在 polling
        // 中反复 mint/consume 来掩盖 send-terminal ledger 的真实完成边界。
        let capability = try XCTUnwrap(server.completedPublicationCapability(
            itemURL: itemURL, itemGeneration: 19,
            publicationSequence: snapshot.publicationSequence))
        return try XCTUnwrap(
            server.consumeCompletedPublicationCapability(capability))
    }

    static func partition(_ whole: Range<Int>, count: Int) -> [Range<Int>] {
        precondition(count > 0 && whole.count >= count)
        return (0..<count).map { index in
            let lower = whole.lowerBound + whole.count * index / count
            let upper = whole.lowerBound + whole.count * (index + 1) / count
            return lower..<upper
        }
    }

    static func etag(_ body: Data) -> String {
        "\"" + Data(SHA256.hash(data: body)).map { String(format: "%02x", $0) }.joined() + "\""
    }

    final func waitUntil(timeout: TimeInterval = 2, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if predicate() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        } while Date() < deadline
        return predicate()
    }

    /// MainActor 上的生产 relay 通过 DispatchQueue.main 投递；同步轮询会把它饿死。
    /// 这里仅让出执行权，不调用 coordinator 私有 consumer，也不以 sleep 猜时序。
    @MainActor
    final func waitUntilOnMainActor(
        timeout: Duration = .seconds(2),
        _ predicate: () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if predicate() { return true }
            await Task.yield()
        }
        return predicate()
    }

    static func rawRequest(port: UInt16, method: String = "GET", target: String,
                                   headers: [String: String] = [:], rawAdditionalHeaders: String? = nil) throws -> HTTPReply {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.ENOTSOCK) }
        defer { Darwin.close(descriptor) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) { pointer in
            setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, pointer, socklen_t(MemoryLayout<timeval>.size))
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ECONNREFUSED) }
        var fields = headers
        if fields["Host"] == nil { fields["Host"] = "127.0.0.1:\(port)" }
        fields["Connection"] = "close"
        var request = "\(method) \(target) HTTP/1.1\r\n"
        for key in fields.keys.sorted() { request += "\(key): \(fields[key]!)\r\n" }
        if let rawAdditionalHeaders { request += rawAdditionalHeaders + "\r\n" }
        request += "\r\n"
        let sent = request.withCString { Darwin.send(descriptor, $0, strlen($0), 0) }
        guard sent == request.utf8.count else { throw POSIXError(.EIO) }
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count > 0 { received.append(contentsOf: buffer.prefix(count)); continue }
            if count == 0 { break }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return try HTTPReply(received)
    }

    static func nonLoopbackIPv4Addresses() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var result: [String] = []
        var cursor = first
        while let interface = cursor?.pointee {
            defer { cursor = interface.ifa_next }
            guard let address = interface.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var value = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr
            }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &value, &text, socklen_t(text.count)) != nil else { continue }
            let bytes = text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            let host = String(decoding: bytes, as: UTF8.self)
            if host != "127.0.0.1" && host != "0.0.0.0" { result.append(host) }
        }
        return Array(Set(result)).sorted()
    }

    static func canConnectIPv4(_ host: String, port: UInt16) -> Bool {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { return false }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        } == 0
    }

    static func canConnectIPv6(port: UInt16) -> Bool {
        let descriptor = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        address.sin6_addr = in6addr_loopback
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        } == 0
    }

    final func rawRequest(port: UInt16, method: String = "GET", target: String,
                            headers: [String: String] = [:], rawAdditionalHeaders: String? = nil) throws -> HTTPReply {
        try Self.rawRequest(port: port, method: method, target: target,
                            headers: headers, rawAdditionalHeaders: rawAdditionalHeaders)
    }

    final func assertCompressedAuthorityRejectsCrossedLifecycle(
        codec: HLSAudioCodec,
        nonce: UInt64
    ) async throws {
        let lifecycle = AudioServiceLeaseTestHarness.makeLifecycle(outputNonce: nonce)
        let crossedLifecycle = AudioServiceLeaseTestHarness.makeLifecycle(
            outputNonce: nonce + 1)
        let fixture = try await Task21CompressedLifecycleHTTPFixture.start(
            codec: codec,
            outputLifecycleEpoch: lifecycle)
        addTeardownBlock { await fixture.shutdownWriter() }
        try fixture.beginPreparationHistory()
        defer { fixture.shutdown() }
        let item = AVPlayerItemInstanceIdentity(outputLifecycleEpoch: lifecycle,
                                                itemGeneration: fixture.itemGeneration)
        let crossedItem = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: crossedLifecycle,
            itemGeneration: fixture.itemGeneration)

        XCTAssertNoThrow(try fixture.server.makeAVPlayerPreparationRequest(
            item: item,
            publicationSequence: fixture.publicationSequence))
        XCTAssertThrowsError(try fixture.server.makeAVPlayerPreparationRequest(
            item: crossedItem,
            publicationSequence: fixture.publicationSequence)) { error in
            XCTAssertEqual(error as? LoopbackHTTPServerError, .invalidConfiguration)
        }

        try await fixture.serveCompletedPublication()
        let capability = try XCTUnwrap(fixture.server.completedPublicationCapability(
            itemURL: fixture.itemURL,
            itemGeneration: fixture.itemGeneration,
            publicationSequence: fixture.publicationSequence))
        let completed = try XCTUnwrap(
            fixture.server.consumeCompletedPublicationCapability(capability))
        let selection = try XCTUnwrap(completed.audioSelectionCapability)
        XCTAssertEqual(selection.outputLifecycleEpoch, lifecycle)

        switch try fixture.server.makePlayerItemTimelineMappingAuthority(
            endpointAuthority: nil,
            completedPublication: completed,
            itemURL: fixture.itemURL,
            item: crossedItem,
            publicationSequence: fixture.publicationSequence,
            expectedSelection: selection) {
        case .invalid:
            break
        case .waitingForSelection, .ready:
            XCTFail("同 generation 的压缩音频 publication 不得跨 output lifecycle 签时间轴")
        }

        let timeline: PlayerItemTimelineMappingAuthority
        switch try fixture.server.makePlayerItemTimelineMappingAuthority(
            endpointAuthority: nil,
            completedPublication: completed,
            itemURL: fixture.itemURL,
            item: item,
            publicationSequence: fixture.publicationSequence,
            expectedSelection: selection) {
        case .ready(let authority):
            timeline = authority
        case .waitingForSelection, .invalid:
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        XCTAssertEqual(timeline.outputLifecycleEpoch, lifecycle)
        XCTAssertTrue(timeline.matches(
            itemURL: fixture.itemURL,
            item: item,
            publicationSequence: fixture.publicationSequence,
            selection: selection))
        XCTAssertFalse(timeline.matches(
            itemURL: fixture.itemURL,
            item: crossedItem,
            publicationSequence: fixture.publicationSequence,
            selection: selection),
            "旧 lifecycle 的 timeline authority 不得认证同 generation 的新 item")
    }
}

final class Task21CompressedLifecycleHTTPFixture: @unchecked Sendable {
    let publication: Task21CompressedLifecyclePublication
    let server: LoopbackHTTPServer
    private var evidenceSource: LoopbackAVPlayerPreparationEvidenceSource?
    let itemURL: URL
    let publicationSequence: UInt64
    let itemGeneration: UInt64

    private init(publication: Task21CompressedLifecyclePublication,
                 server: LoopbackHTTPServer) throws {
        self.publication = publication
        self.server = server
        itemGeneration = publication.declaration.itemGeneration
        publicationSequence = try XCTUnwrap(
            publication.publisher.visible?.publicationSequence)
        let path = try publication.declaration.playlistURI(participantID: 2)
        itemURL = try XCTUnwrap(URL(string: path,
                                    relativeTo: server.baseURL)?.absoluteURL)
    }

    static func start(codec: HLSAudioCodec,
                      outputLifecycleEpoch: OutputLifecycleEpoch) async throws
        -> Task21CompressedLifecycleHTTPFixture {
        let box = Task21CompressedLifecyclePublicationBox()
        let server = try await LoopbackHTTPSessionFactory().startPreparingAsynchronously(
            itemGeneration: 20,
            now: { 0 },
            logger: { _ in },
            responseFailure: { _, _ in }
        ) { token in
            let publication = try await Task21CompressedLifecyclePublication(
                loopbackSession: token,
                codec: codec,
                outputLifecycleEpoch: outputLifecycleEpoch)
            box.value = publication
            return LoopbackPreparedPublication(
                store: publication.store,
                declaration: publication.declaration,
                snapshot: try XCTUnwrap(publication.publisher.visible))
        }
        return try Task21CompressedLifecycleHTTPFixture(
            publication: XCTUnwrap(box.value),
            server: server)
    }

    func beginPreparationHistory() throws {
        precondition(evidenceSource == nil)
        let source = try LoopbackAVPlayerPreparationEvidenceSource.make(server: server)
        XCTAssertTrue(source.preparationOwner.isHistoryActive)
        evidenceSource = source
    }

    func threeSecondPrefix() throws -> [HLSResourceKey] {
        let playlist = try XCTUnwrap(publication.publisher.visible?.media[2])
        let firstKey = try XCTUnwrap(playlist.resources.first)
        let firstMap = try XCTUnwrap(publication.store.decodeCoverageMap(for: firstKey))
        let start = try XCTUnwrap(firstMap.samples.first).presentationRange.start
        let requiredEnd = try start.adding(.init(value: 3, timescale: 1))
        var prefix: [HLSResourceKey] = []
        for key in playlist.resources {
            prefix.append(key)
            let map = try XCTUnwrap(publication.store.decodeCoverageMap(for: key))
            let end = try XCTUnwrap(map.samples.last).presentationRange.end
            if CMTimeCompare(end.cmTime, requiredEnd.cmTime) >= 0 { return prefix }
        }
        throw AVPlayerItemCoordinatorFailure.insufficientCoverage
    }

    func shutdownWriter() async { await publication.shutdownWriter() }

    func serveCompletedPublication() async throws {
        let snapshot = try XCTUnwrap(publication.publisher.visible)
        let playlist = try XCTUnwrap(snapshot.media[2])
        var urls = [itemURL]
        urls += try (playlist.initializationResources + playlist.resources).map {
            try XCTUnwrap(URL(string: server.path(for: $0),
                              relativeTo: server.baseURL)?.absoluteURL)
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for url in urls {
            let (body, response) = try await session.data(from: url)
            XCTAssertEqual(try XCTUnwrap(response as? HTTPURLResponse).statusCode, 200)
            XCTAssertFalse(body.isEmpty)
        }
    }

    func shutdown() {
        evidenceSource?.retirePreparation()
        evidenceSource = nil
        _ = waitUntil(timeout: 2) {
            server.usage.connections == 0 && server.usage.activeResponses == 0
        }
        let ticket = server.closeAdmission()
        try? server.drain(cleanupTicket: ticket)
        try? server.retire(cleanupTicket: ticket)
    }
}

final class Task21CompressedLifecyclePublication: @unchecked Sendable {
    let store: SealedMediaStore
    let declaration: HLSItemDeclaration
    let publisher: HLSPublicationCoordinator
    private let track: Task21CompressedLifecycleTrack

    func shutdownWriter() async { await track.shutdown() }

    init(loopbackSession: LoopbackSessionToken,
         codec: HLSAudioCodec,
         outputLifecycleEpoch: OutputLifecycleEpoch) async throws {
        track = try await Task21CompressedLifecycleTrack(
            codec: codec,
            outputLifecycleEpoch: outputLifecycleEpoch)
        store = SealedMediaStore(loopbackSession: loopbackSession,
                                 itemGeneration: 20)
        declaration = HLSItemDeclaration(
            itemGeneration: 20,
            token: loopbackSession.value,
            video: nil,
            audio: [.init(
                participantID: 2,
                renditionID: codec == .ac3 ? "ac3-2" : "eac3-2",
                codec: codec,
                channels: 2,
                language: nil,
                score: 100,
                peakEnvelope: codec == .ac3 ? 640_000 : 6_208_000)])
        let candidate = try store.registerAudioCandidate(
            initialization: track.initialization,
            proof: track.proof,
            declaration: declaration)
        publisher = try HLSPublicationCoordinator(
            store: store,
            participants: [.init(
                initialization: track.initialization,
                proof: track.proof,
                relay: track.relay,
                candidateTicket: candidate.ticket,
                candidate: candidate)],
            declaration: declaration,
            anchor: .init(mediaOrigin: .init(value: 0, timescale: 1),
                          utcMilliseconds: 1_788_912_000_000))
        for _ in 0..<6 {
            let packet = try track.next()
            _ = try publisher.offer(packet.object,
                                    receipt: packet.receipt,
                                    relay: packet.relay,
                                    ticket: publisher.ticket,
                                    now: 0)
        }
        guard publisher.visible != nil else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
    }
}

final class Task21CompressedLifecycleTrack: @unchecked Sendable {
    let relay: SegmentReportRelay
    let initialization: SealedMediaObject
    let proof: EpochFormatProof

    private let codec: HLSAudioCodec
    private let admission: AudioBranchAdmissionIdentity
    private let accessUnitSource: AccessUnitSource
    private let collector = Task21CompressedLifecycleCollector()
    private let boundary: SegmentBoundaryCoordinator
    private var writer: SegmentedFMP4Writer?
    private let inputOwnership = HLSWriterAcceptanceProbe()
    private let timeline: SegmentTimelineValidator
    private var media: [SealedMediaObject]
    private var nextSequence: UInt64 = 0

    init(codec: HLSAudioCodec,
         outputLifecycleEpoch: OutputLifecycleEpoch,
         nativeInputObserver: (@Sendable (CMBlockBuffer) -> Void)? = nil) async throws {
        self.codec = codec
        let binding = FMP4WriterBinding(
            outputLifecycleEpoch: outputLifecycleEpoch,
            itemGeneration: .init(rawValue: 20),
            mediaEpoch: .init(rawValue: 1),
            publicationParticipantID: .init(rawValue: 2),
            renditionIdentity: .init(rawValue: 2),
            writerIdentity: .init(rawValue:
                try PlaybackIdentityAllocator.shared.next(in: .nonce)))
        let owner = CompressedAudioBranchOwnerIdentity.audioVideo(
            outputLifecycleEpoch: binding.outputLifecycleEpoch,
            itemGeneration: binding.itemGeneration,
            mediaEpoch: binding.mediaEpoch,
            publicationParticipantID: binding.publicationParticipantID,
            renditionIdentity: binding.renditionIdentity)
        let admissionSeed = try PlaybackIdentityAllocator.shared.next(in: .nonce)
        switch codec {
        case .ac3:
            admission = .directCompressed(
                owner,
                branchGeneration: admissionSeed,
                admissionFenceRevision: admissionSeed + 1)
        case .eac3:
            admission = .eac3Aggregation(
                owner,
                branchGeneration: admissionSeed,
                admissionFenceRevision: admissionSeed + 1)
        case .aac, .sourceAAC:
            throw LoopbackHTTPServerError.invalidConfiguration
        }
        accessUnitSource = try AccessUnitSource(codec: codec, admission: admission)
        relay = SegmentReportRelay(
            binding: binding,
            limits: .audio,
            capacity: 8,
            objectSink: collector.append)
        boundary = try SegmentBoundaryCoordinator(
            mode: .audioOnly(epochStart: .zero))
        let firstSource = try accessUnitSource.makeAccessUnit(at: .zero)
        let first = firstSource.accessUnit
        let trackKind: SegmentedFMP4TrackKind = codec == .ac3 ? .ac3 : .eac3
        let accessUnitKind: SegmentAudioAccessUnitKind = codec == .ac3
            ? .ac3(sampleRate: first.sampleRate)
            : .eac3Aggregated(sampleRate: first.sampleRate,
                              sampleCount: first.sampleCount)
        try boundary.registerAudioRendition(
            binding.renditionIdentity,
            accessUnit: accessUnitKind,
            firstEffectiveStart: first.presentationStart)
        let createdWriter = try SegmentedFMP4Writer(
            binding: binding,
            trackKind: trackKind,
            sourceFormatHint: try Self.compressedAudioFormat(for: first),
            boundarySession: boundary.session,
            compressedFormatConfiguration: first.formatConfiguration,
            relay: relay,
            systemFactory: AVAssetSegmentedFMP4SystemWriterFactory(),
            acceptanceProbe: inputOwnership)
#if DEBUG
        if let nativeInputObserver {
            try createdWriter.observeNativeInputAliasesForTesting(nativeInputObserver)
        }
#endif
        let resolvedInitialization: SealedMediaObject
        let resolvedMedia: [SealedMediaObject]
        let resolvedProof: EpochFormatProof
        do {
            try createdWriter.start(at: .zero)
            try await Self.append(first, writer: createdWriter,
                            boundary: boundary,
                            coordinator: firstSource.coordinator)
            var previousBundle = first.writerSubmission.bundleIdentity
            var presentationTimeStamp = CMTime(
                value: Int64(first.sampleCount),
                timescale: first.sampleRate)
            for _ in 1..<224 {
                let nextSource = try accessUnitSource.makeAccessUnit(at: presentationTimeStamp)
                let accessUnit = nextSource.accessUnit
                XCTAssertTrue(nextSource.coordinator === firstSource.coordinator,
                              "Every AU in this track must use its original semantic authority")
                XCTAssertEqual(accessUnit.admissionIdentity, admission)
                XCTAssertEqual(accessUnit.presentationStart, presentationTimeStamp)
                XCTAssertNotEqual(accessUnit.writerSubmission.bundleIdentity, previousBundle,
                                  "Coordinator reuse must still issue a fresh admitted AU identity")
                previousBundle = accessUnit.writerSubmission.bundleIdentity
                try await Self.append(accessUnit, writer: createdWriter,
                                boundary: boundary,
                                coordinator: nextSource.coordinator)
                presentationTimeStamp = CMTimeAdd(
                    presentationTimeStamp,
                    CMTime(value: Int64(accessUnit.sampleCount),
                           timescale: accessUnit.sampleRate))
                if collector.mediaCount >= 6 { break }
            }
            guard collector.waitFor(initializationCount: 1, mediaCount: 6,
                                    timeout: 10) else {
                throw AVPlayerItemCoordinatorFailure.insufficientCoverage
            }
            resolvedInitialization = try XCTUnwrap(collector.takeInitialization())
            resolvedMedia = collector.takeMedia(count: 6)
            guard resolvedMedia.count == 6 else {
                throw AVPlayerItemCoordinatorFailure.insufficientCoverage
            }
            resolvedProof = try FinalFMP4Validator(
                binding: binding,
                mediaType: .audio).validateInitialization(resolvedInitialization)
        } catch {
            _ = await createdWriter.cancelAwaitingCompletion()
            throw error
        }
        writer = createdWriter
        initialization = resolvedInitialization
        media = resolvedMedia
        proof = resolvedProof
        timeline = SegmentTimelineValidator(proof: resolvedProof,
                                            firstLogicalSequence: 0)
    }

    // A compressed track owns one semantic input authority for its whole stream.
    // Recreating the harness per AU retained a new coordinator through every
    // writer submission, exhausting its bounded registry before six segments.
    private enum AccessUnitSource {
        case ac3(Task17AC3Harness)
        case eac3(Task17EAC3Harness)

        init(codec: HLSAudioCodec, admission: AudioBranchAdmissionIdentity) throws {
            let seed = try PlaybackIdentityAllocator.shared.next(in: .nonce)
            switch codec {
            case .ac3: self = .ac3(try Task17AC3Harness(seed: seed, admission: admission))
            case .eac3: self = .eac3(try Task17EAC3Harness(seed: seed, admission: admission))
            case .aac, .sourceAAC: throw LoopbackHTTPServerError.invalidConfiguration
            }
        }

        func makeAccessUnit(at presentationTimeStamp: CMTime) throws
            -> (accessUnit: CompressedAudioAccessUnit,
                coordinator: AudioServiceSemanticCoordinator) {
            switch self {
            case .ac3(let harness):
                return (try harness.makeAccessUnit(presentationTimeStamp: presentationTimeStamp),
                        harness.coordinator)
            case .eac3(let harness):
                return (try harness.makeSixMemberAccessUnit(presentationBase: presentationTimeStamp),
                        harness.coordinator)
            }
        }
    }

    func shutdown() async {
        await cancelAndReleaseWriter()
        // Cancellation joins submitted transactions, not the final native block
        // aliases. Release this fixture's real writer owner, then observe only
        // the original FreeBlock-backed accounting. The existing XCTest budget
        // supervises this physical tail; no credit or timeout is manufactured.
        while inputOwnership.snapshot.liveInputCount != 0 { await Task.yield() }
        XCTAssertEqual(inputOwnership.snapshot.liveInputCount, 0,
                       "native cancellation terminal must release every submitted AU owner")
    }

    private func cancelAndReleaseWriter() async {
        defer { writer = nil }
        _ = await writer?.cancelAwaitingCompletion()
    }

    deinit { _ = writer?.cancel() }

    func next() throws -> Task19Packet {
        guard !media.isEmpty else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        let object = media.removeFirst()
        let receipt = try timeline.validate(object, using: proof)
        nextSequence += 1
        return Task19Packet(object: object, receipt: receipt, relay: relay)
    }

    private static func append(
        _ accessUnit: CompressedAudioAccessUnit,
        writer: SegmentedFMP4Writer,
        boundary: SegmentBoundaryCoordinator,
        coordinator: AudioServiceSemanticCoordinator
    ) async throws {
        try await writer.appendCompressedAwaitingReadiness(
            accessUnit.writerSubmission,
            coordinator: coordinator,
            ticket: boundary.issueCompressedAudioAppend(
                for: accessUnit,
                writerBinding: writer.binding))
    }

    private static func compressedAudioFormat(
        for accessUnit: CompressedAudioAccessUnit
    ) throws -> CMFormatDescription {
        let formatID: AudioFormatID
        switch accessUnit.codec {
        case .ac3:
            formatID = kAudioFormatAC3
        case .eac3:
            formatID = kAudioFormatEnhancedAC3
        default:
            throw LoopbackHTTPServerError.invalidConfiguration
        }
        var stream = AudioStreamBasicDescription(
            mSampleRate: Float64(accessUnit.sampleRate),
            mFormatID: formatID,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(accessUnit.sampleCount),
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(accessUnit.channelCount),
            mBitsPerChannel: 0,
            mReserved: 0)
        let cookie = accessUnit.formatConfiguration.serializedBox
        var result: CMAudioFormatDescription?
        let status = cookie.withUnsafeBytes { bytes in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &stream,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: cookie.count,
                magicCookie: bytes.baseAddress,
                extensions: nil,
                formatDescriptionOut: &result)
        }
        guard status == noErr, let result else {
            throw AACRenditionFailure.framework(status)
        }
        return result
    }
}

final class Task21CompressedLifecycleCollector: @unchecked Sendable {
    private let condition = NSCondition()
    private var objects: [SealedMediaObject] = []

    var mediaCount: Int {
        condition.withLock { objects.count(where: { $0.kind == .media }) }
    }

    func append(_ object: SealedMediaObject) {
        condition.withLock {
            objects.append(object)
            condition.broadcast()
        }
    }

    func waitFor(initializationCount: Int, mediaCount: Int,
                 timeout: TimeInterval) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while objects.count(where: { $0.kind == .initialization }) < initializationCount
            || objects.count(where: { $0.kind == .media }) < mediaCount {
            if !condition.wait(until: deadline) { return false }
        }
        return true
    }

    func takeInitialization() -> SealedMediaObject? {
        condition.withLock {
            guard let index = objects.firstIndex(where: {
                $0.kind == .initialization
            }) else { return nil }
            return objects.remove(at: index)
        }
    }

    func takeMedia(count: Int) -> [SealedMediaObject] {
        condition.withLock {
            var result: [SealedMediaObject] = []
            while result.count < count,
                  let index = objects.firstIndex(where: { $0.kind == .media }) {
                result.append(objects.remove(at: index))
            }
            return result
        }
    }
}

final class Task21CompressedLifecyclePublicationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Task21CompressedLifecyclePublication?
    var value: Task21CompressedLifecyclePublication? {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

enum FinalSelectionLifecycleStage: CaseIterable {
    case beforePrepare
    case authorized
    case activated
}

@MainActor
final class Review2LoopbackCoordinatorHarness {
    let driver: Review2LoopbackDriver
    let coordinator: AVPlayerItemCoordinator
    private let backend: Review2LoopbackBackend
    private let graph: OutputGraphFixture
    private let finalInitialFixture: FinalReview2InitialHTTPFixture?

    var hasRegisteredSuspend: Bool {
        graph.registry.outputResourceContextSnapshot()?.suspend != nil
            || backend.suspendCallCount > 0
    }
    var backendRetireCount: Int { backend.retireCallCount }
    var backendReprepareCount: Int { backend.reprepareCallCount }
    var backendErrorDescription: String { String(describing: backend.lastError) }
    var retiredGraphReservation: AVPlayerRetainedGraphReservationSnapshot? {
        backend.retiredGraphReservation
    }
    var currentItemGeneration: UInt64? { coordinator.currentItemIdentity?.itemGeneration }
    var currentItemIdentity: AVPlayerItemInstanceIdentity? { coordinator.currentItemIdentity }
    var finalServer: LoopbackHTTPServer? { finalInitialFixture?.server }
    var finalSnapshot: HLSPublishedSnapshot? { finalInitialFixture?.snapshot }

    func advanceFinalPublication() throws -> HLSPublishedSnapshot {
        let fixture = try XCTUnwrap(finalInitialFixture)
        XCTAssertEqual(try fixture.publication.publisher.publish(
            ticket: fixture.publication.publisher.ticket,
            now: 2_000_000_000, naturalEnd: true), .published)
        return try XCTUnwrap(fixture.publication.publisher.visible)
    }

    private init(driver: Review2LoopbackDriver,
                 coordinator: AVPlayerItemCoordinator,
                 backend: Review2LoopbackBackend,
                 graph: OutputGraphFixture,
                 finalInitialFixture: FinalReview2InitialHTTPFixture) {
        self.driver = driver
        self.coordinator = coordinator
        self.backend = backend
        self.graph = graph
        self.finalInitialFixture = finalInitialFixture
    }

    static func makeFinal(enablesReplacement: Bool = false) async throws
        -> Review2LoopbackCoordinatorHarness {
        let backend = Review2LoopbackBackend(enablesReplacement: enablesReplacement)
        let graph = try OutputGraphFixture(backendObject: backend)
        let fixture = try await FinalReview2InitialHTTPFixture.start(
            outputLifecycleEpoch: graph.lifecycle)
        let driver = Review2LoopbackDriver()
        let evidence = try LoopbackAVPlayerPreparationEvidenceSource.make(server: fixture.server)
        let coordinator = try AVPlayerItemCoordinator(
            driver: driver, evidenceSource: evidence,
            backendPublicationReplacementAuthoritySlot:
                backend.backendPublicationReplacementAuthoritySlot)
        backend.attach(coordinator)
        backend.configure(identity: graph.lifecycle.backendIdentity,
                          itemGeneration: 19)
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: graph.lifecycle, itemGeneration: 19)
        let bundle = try LoopbackAVPlayerPreparationBundle(
            evidenceSource: evidence, item: item,
            publicationSequence: fixture.snapshot.publicationSequence)
        try coordinator.install(bundle.request)
        return Review2LoopbackCoordinatorHarness(
            driver: driver, coordinator: coordinator, backend: backend,
            graph: graph, finalInitialFixture: fixture)
    }

    func prepareAndActivate() async throws {
        try await prepareOnly()
        try await activateOnly()
        driver.emitPlaying()
    }

    func prepareOnly() async throws {
        let source = try XCTUnwrap(
            graph.registry.outputResourceContextSnapshot()?.sourceTask)
        XCTAssertTrue(graph.registry.startOutputPrepareOperation(source))
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(source),
              backend.prepared != nil else {
            print("LOOPBACK_PREPARE_FAILURE error=\(String(describing: backend.lastError)) phase=\(coordinator.phase) history=\(PlaybackDiagnosticTracker.shared.recentHistory)")
            throw backend.lastError ?? AVPlayerItemCoordinatorFailure.staleIdentity
        }
    }

    func activateOnly() async throws {
        let context = try XCTUnwrap(graph.registry.outputResourceContextSnapshot())
        let activation = try XCTUnwrap(graph.registry.beginOutputActivation(
            contextNonce: context.contextNonce))
        XCTAssertTrue(graph.registry.startOutputActivationOperation(activation))
        guard case .succeeded = await graph.registry.joinOutputBackendOperation(activation),
              case .armed = backend.activationResult else {
            throw backend.lastError ?? AVPlayerItemCoordinatorFailure.staleIdentity
        }
    }

    func startHeldActivation() async -> Task<Void, Never> {
        driver.holdPlayCompletion = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.activateOnly()
        }
        await driver.waitForPlayEntry()
        return task
    }

    func releaseHeldActivation() { driver.releasePlayCompletion() }

    func shutdownReplacement() {
        backend.shutdownReplacement()
        finalInitialFixture?.shutdown()
    }
}

@MainActor
final class Review2LoopbackDriver: AVPlayerDriving {
    var disconnectedFromSystemAudio = false
    func setDisconnectedFromSystemAudio(_ disconnected: Bool,
        item: AVPlayerItemInstanceIdentity) async throws(AVPlayerItemCoordinatorFailure) {
        guard currentItemIdentity == item else { throw .staleIdentity }
        disconnectedFromSystemAudio = disconnected
    }
    var seekAction: (() throws -> Void)?
    var rate: Float = 0
    var timeControlStatus: AVPlayer.TimeControlStatus = .paused
    var currentItemIdentity: AVPlayerItemInstanceIdentity?
    private var statusRelay: (@MainActor @Sendable (
        AVPlayer.TimeControlStatus, AVPlayerItemInstanceIdentity, ActivationEpoch
    ) -> Void)?
    private var statusActivation: ActivationEpoch?
    private(set) var playCallCount = 0
    var holdPlayCompletion = false
    var holdPauseCompletion = false
    private var pauseCompletion: CheckedContinuation<Void, Never>?
    var hasHeldPauseCompletion: Bool { pauseCompletion != nil }
    private var playEntered = false
    private var playEntryWaiter: CheckedContinuation<Void, Never>?
    private var playCompletion: CheckedContinuation<Void, Never>?

    func install(url: URL, identity: AVPlayerItemInstanceIdentity) throws {
        currentItemIdentity = identity
        rate = 0
        timeControlStatus = .paused
    }

    func waitUntilReady(item: AVPlayerItemInstanceIdentity) async throws
        -> AVPlayerItemInstanceIdentity { item }

    func seek(to time: ExactMediaTime, item: AVPlayerItemInstanceIdentity,
              playhead: PreparedPlayheadIdentity) async throws -> AVPlayerSeekReceipt {
        try seekAction?()
        return .init(item: item, playhead: playhead, actualTime: time)
    }

    func waitForLoadedTimeRanges(item: AVPlayerItemInstanceIdentity,
                                 playhead: PreparedPlayheadIdentity,
                                 covering requested: ExactMediaInterval) async throws
        -> AVPlayerLoadedRangeReceipt { .init(item: item, playhead: playhead, requested: requested) }

    func preroll(item: AVPlayerItemInstanceIdentity,
                 playhead: PreparedPlayheadIdentity) async throws -> AVPlayerPrerollReceipt {
        .init(item: item, playhead: playhead, succeeded: true)
    }

    func play(invocation: ControlTaskRegistry.BackendPositiveRateInvocation,
              item: AVPlayerItemInstanceIdentity) async throws {
        guard currentItemIdentity == item else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        guard invocation.performPositiveRateSideEffect({
            playCallCount += 1
            rate = 1
            timeControlStatus = .waitingToPlayAtSpecifiedRate
        }) else {
            throw AVPlayerItemCoordinatorFailure.staleIdentity
        }
        playEntered = true
        playEntryWaiter?.resume()
        playEntryWaiter = nil
        if holdPlayCompletion {
            await withCheckedContinuation { playCompletion = $0 }
        }
    }

    func installTimeControlStatusRelay(item: AVPlayerItemInstanceIdentity,
        activation: ActivationEpoch,
        handler: @escaping @MainActor @Sendable (
            AVPlayer.TimeControlStatus, AVPlayerItemInstanceIdentity, ActivationEpoch
        ) -> Void) throws {
        statusRelay = handler
        statusActivation = activation
    }

    func installAccessLogURIObservation(
        item: AVPlayerItemInstanceIdentity,
        classify: @escaping @Sendable (URL) -> AccessLogURIClassification,
        handler: @escaping @MainActor @Sendable (AccessLogURIClassification, AVPlayerItemInstanceIdentity) -> Void
    ) throws {}

    func cancelPendingPrerolls(item: AVPlayerItemInstanceIdentity) {}
    func pause(item: AVPlayerItemInstanceIdentity) {
        rate = 0
        timeControlStatus = .paused
    }
    func waitUntilPaused(item: AVPlayerItemInstanceIdentity) async throws {
        guard timeControlStatus == .paused else {
            throw AVPlayerItemCoordinatorFailure.directPauseNotConfirmed
        }
    }
    func directState(item: AVPlayerItemInstanceIdentity) async throws(AVPlayerItemCoordinatorFailure) -> AVPlayerDirectState {
        if holdPauseCompletion {
            await withCheckedContinuation { pauseCompletion = $0 }
        }
        return .init(item: item, rate: rate, timeControlStatus: timeControlStatus)
    }
    func replaceCurrentItemWithNil(item: AVPlayerItemInstanceIdentity) {
        if currentItemIdentity == item { currentItemIdentity = nil }
    }
    func removeObservers(item: AVPlayerItemInstanceIdentity) {
        statusRelay = nil
        statusActivation = nil
    }
    func preparationFenceReached(_ fence: AVPlayerPreparationFence,
                                 item: AVPlayerItemInstanceIdentity) {}
    func constrainPlaybackEnd(to time: ExactMediaTime,
                              item: AVPlayerItemInstanceIdentity) throws {}
    func installNaturalEndTerminalHandler(
        item: AVPlayerItemInstanceIdentity,
        handler: @escaping @MainActor @Sendable (
            AVPlayerNaturalEndTerminalCapability, AVPlayerItemInstanceIdentity
        ) -> Void
    ) throws { _ = handler }
    func consumeNaturalEndTerminal(
        _ capability: AVPlayerNaturalEndTerminalCapability,
        item: AVPlayerItemInstanceIdentity
    ) -> AVPlayerNaturalEndTerminalResult? { nil }

    func emitPlaying() {
        guard let item = currentItemIdentity, let activation = statusActivation else { return }
        timeControlStatus = .playing
        statusRelay?(.playing, item, activation)
    }

    func waitForPlayEntry() async {
        if playEntered { return }
        await withCheckedContinuation { playEntryWaiter = $0 }
    }

    func releasePauseCompletion() {
        holdPauseCompletion = false
        pauseCompletion?.resume()
        pauseCompletion = nil
    }

    func releasePlayCompletion() {
        holdPlayCompletion = false
        playCompletion?.resume()
        playCompletion = nil
    }
}

final class Review2LoopbackBackend: PlaybackBackend,
    BackendPublicationReplacementAuthorityInstalling, @unchecked Sendable {
    private let lock = NSLock()
    private var coordinator: AVPlayerItemCoordinator!
    private let replacementAuthoritySlot:
        ControlTaskRegistry.BackendPublicationReplacementAuthoritySlot
    private let enablesReplacement: Bool
    private var replacementFixtureValue: FinalReplacementHTTPFixture?
    private var configuredIdentity = PlaybackBackendIdentity(
        sessionIdentity: .init(sessionID: 0, requestID: UUID()), backendGeneration: 0)
    private var configuredItemGeneration: UInt64?
    private var preparedValue: PreparedAVPlayerItem?
    private var activationValue: BackendActivationResult?
    private var errorValue: Error?
    private var suspendCallCountValue = 0
    private var retireCallCountValue = 0
    private var reprepareCallCountValue = 0
    private var retiredGraphReservationValue:
        AVPlayerRetainedGraphReservationSnapshot?

    @MainActor
    init(coordinator: AVPlayerItemCoordinator,
         enablesReplacement: Bool = false) {
        self.coordinator = coordinator
        self.enablesReplacement = enablesReplacement
        replacementAuthoritySlot = coordinator.backendPublicationReplacementAuthoritySlot
    }

    init(enablesReplacement: Bool) {
        coordinator = nil
        self.enablesReplacement = enablesReplacement
        replacementAuthoritySlot = .init()
    }

    @MainActor
    func attach(_ coordinator: AVPlayerItemCoordinator) {
        precondition(coordinator.backendPublicationReplacementAuthoritySlot
            === replacementAuthoritySlot)
        precondition(self.coordinator == nil)
        self.coordinator = coordinator
    }
    var identity: PlaybackBackendIdentity { lock.withLock { configuredIdentity } }
    var presentation: PlaybackPresentation? { nil }
    var outputItemGeneration: UInt64? { lock.withLock { configuredItemGeneration } }
    var backendPublicationReplacementAuthoritySlot:
        ControlTaskRegistry.BackendPublicationReplacementAuthoritySlot {
        replacementAuthoritySlot
    }
    var prepared: PreparedAVPlayerItem? { lock.withLock { preparedValue } }
    var activationResult: BackendActivationResult? { lock.withLock { activationValue } }
    var lastError: Error? { lock.withLock { errorValue } }
    var suspendCallCount: Int { lock.withLock { suspendCallCountValue } }
    var retireCallCount: Int { lock.withLock { retireCallCountValue } }
    var reprepareCallCount: Int { lock.withLock { reprepareCallCountValue } }
    var retiredGraphReservation: AVPlayerRetainedGraphReservationSnapshot? {
        lock.withLock { retiredGraphReservationValue }
    }

    func shutdownReplacement() {
        lock.withLock { replacementFixtureValue }?.shutdown()
    }

    func configure(identity: PlaybackBackendIdentity, itemGeneration: UInt64) {
        lock.withLock {
            configuredIdentity = identity
            configuredItemGeneration = itemGeneration
        }
    }

    func prepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        do {
            let prepared = try await coordinator.prepareCurrentItem(invocation: invocation)
            lock.withLock { preparedValue = prepared }
        } catch {
            lock.withLock { errorValue = error }
            throw error
        }
    }

    func reprepare(invocation: ControlTaskRegistry.BackendPrepareInvocation) async throws {
        lock.withLock { reprepareCallCountValue += 1 }
        do {
            guard enablesReplacement else {
                throw AVPlayerItemCoordinatorFailure.staleIdentity
            }
            let replacementFixture = try await FinalReplacementHTTPFixture.start(
                outputLifecycleEpoch: invocation.outputLifecycleEpoch)
            do {
                let bundle = try replacementFixture.makeBundle(invocation: invocation)
                try await replacementFixture.serveInitialSelection()
                try await coordinator.installReplacement(bundle, invocation: invocation)
                let prepared = try await coordinator.prepareCurrentItem(invocation: invocation)
                lock.withLock {
                    replacementFixtureValue = replacementFixture
                    preparedValue = prepared
                    configuredItemGeneration = prepared.item.itemGeneration
                }
            } catch {
                replacementFixture.shutdown()
                throw error
            }
        } catch {
            lock.withLock { errorValue = error }
            throw error
        }
    }

    func activateOutput(invocation: ControlTaskRegistry.BackendPositiveRateInvocation) async throws {
        do {
            let activation = try await coordinator.activate(invocation)
            lock.withLock { activationValue = activation }
            guard activation != .rejected else {
                throw AVPlayerItemCoordinatorFailure.staleIdentity
            }
        } catch {
            lock.withLock { errorValue = error }
            throw error
        }
    }

    func suspendOutput(invocation: ControlTaskRegistry.BackendSuspendInvocation) async
        -> BackendSuspendResult {
        lock.withLock { suspendCallCountValue += 1 }
        do {
            let receipt = try await coordinator.stop(invocation)
            let attestation = try await coordinator.attestQuiescence(
                receipt, invocation: invocation, backendIdentity: identity)
            return .quiescent(.avPlayer(attestation))
        } catch {
            lock.withLock { errorValue = error }
            return .requiresRetirement
        }
    }

    func retireOutput(epoch: OutputLifecycleEpoch) async -> BackendTeardownResult {
        do {
            try await coordinator.retireForReplacement(epoch)
            let graph = await coordinator.retainedGraphCapacitySnapshot
            lock.withLock {
                retireCallCountValue += 1
                retiredGraphReservationValue = graph
            }
            return .confirmedLocalOutputStopped
        } catch {
            lock.withLock { errorValue = error }
            return .unconfirmed
        }
    }
}

enum Task21LoopbackCompletionMutation: CaseIterable {
    case acceptedBeforeTerminal
    case head
    case partialRange
    case failedSend
}

struct HTTPReply {
    let status: Int
    let headers: [String: String]
    let body: Data
    init(_ bytes: Data) throws {
        let marker = Data("\r\n\r\n".utf8)
        guard let boundary = bytes.range(of: marker),
              let text = String(data: bytes[..<boundary.lowerBound], encoding: .utf8) else { throw POSIXError(.EPROTO) }
        let lines = text.components(separatedBy: "\r\n")
        guard let code = lines.first?.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) else { throw POSIXError(.EPROTO) }
        status = code
        var parsed: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw POSIXError(.EPROTO) }
            parsed[String(line[..<colon]).lowercased()] = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        }
        headers = parsed
        body = Data(bytes[boundary.upperBound...])
    }
}

final class PersistentHTTPClient {
    private let descriptor: Int32
    private let port: UInt16
    private var buffered = Data()
    init(port: UInt16) throws {
        self.port = port
        descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.ENOTSOCK) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) { pointer in
            setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, pointer, socklen_t(MemoryLayout<timeval>.size))
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { Darwin.close(descriptor); throw POSIXError(.ECONNREFUSED) }
    }
    func request(target: String) throws -> HTTPReply {
        let request = "GET \(target) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: keep-alive\r\n\r\n"
        let sent = request.withCString { Darwin.send(descriptor, $0, strlen($0), 0) }
        guard sent == request.utf8.count else { throw POSIXError(.EIO) }
        let marker = Data("\r\n\r\n".utf8)
        while true {
            if let boundary = buffered.range(of: marker),
               let header = String(data: buffered[..<boundary.lowerBound], encoding: .utf8) {
                let contentLength = header.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)) } ?? 0
                let headerBytes = buffered.distance(from: buffered.startIndex, to: boundary.upperBound)
                let totalCount = headerBytes + contentLength
                if buffered.count >= totalCount {
                    let response = try HTTPReply(Data(buffered.prefix(totalCount)))
                    buffered = Data(buffered.dropFirst(totalCount))
                    return response
                }
            }
            var bytes = [UInt8](repeating: 0, count: 64 * 1_024)
            let count = Darwin.recv(descriptor, &bytes, bytes.count, 0)
            guard count > 0 else { throw POSIXError(.ECONNRESET) }
            buffered.append(contentsOf: bytes.prefix(count))
        }
    }
    deinit { Darwin.close(descriptor) }
}

final class LockedStrings: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var values: [String] { lock.withLock { storage } }
    func append(_ value: String) { lock.withLock { storage.append(value) } }
}

final class LockedInts: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Int] = []
    var values: [Int] { lock.withLock { storage } }
    func append(_ value: Int) { lock.withLock { storage.append(value) } }
}

final class LockedSelectionCapabilities: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [LoopbackAudioMediaSelectionCapability] = []
    var values: [LoopbackAudioMediaSelectionCapability] { lock.withLock { storage } }
    func append(_ value: LoopbackAudioMediaSelectionCapability) {
        lock.withLock { storage.append(value) }
    }
}

/// Registry replacement 使用的真实 generation20 publication/server bundle。
/// request 只在 Registry 给出新 lifecycle invocation 后组装，绝不复用 generation19 capability。
final class FinalReplacementHTTPFixture: @unchecked Sendable {
    let publication: FinalReplacementPublicationHarness
    let server: LoopbackHTTPServer
    private var ownedEvidenceSource: LoopbackAVPlayerPreparationEvidenceSource?
    var evidenceSource: LoopbackAVPlayerPreparationEvidenceSource { ownedEvidenceSource! }
    let itemURL: URL
    let publicationSequence: UInt64
    let itemGeneration: UInt64

    private init(publication: FinalReplacementPublicationHarness,
                 server: LoopbackHTTPServer) throws {
        self.publication = publication
        self.server = server
        ownedEvidenceSource = try LoopbackAVPlayerPreparationEvidenceSource.make(server: server)
        let playlistPath = try publication.declaration.playlistURI(participantID: 2)
        itemURL = try XCTUnwrap(URL(string: playlistPath,
                                    relativeTo: server.baseURL)?.absoluteURL)
        publicationSequence = try XCTUnwrap(
            publication.publisher.visible?.publicationSequence)
        itemGeneration = publication.declaration.itemGeneration
    }

    static func start(
        outputLifecycleEpoch: OutputLifecycleEpoch,
        itemGeneration: UInt64 = 20,
        responseFailure:
            @escaping @Sendable (HLSResourceKey, CompletedMediaEvidenceError) -> Void = { _, _ in }
    ) async throws
        -> FinalReplacementHTTPFixture {
        let seed = try await Task21RealAACSeed.make(
            itemGeneration: itemGeneration,
            outputLifecycleEpoch: outputLifecycleEpoch)
        let box = FinalReplacementLockedHarness()
        let server = try await LoopbackHTTPSessionFactory().startPreparingAsynchronously(
            itemGeneration: itemGeneration, now: { 0 }, logger: { _ in },
            responseFailure: responseFailure
        ) { token in
            let publication = try FinalReplacementPublicationHarness(
                loopbackSession: token, seed: seed,
                itemGeneration: itemGeneration)
            box.value = publication
            return LoopbackPreparedPublication(
                store: publication.store,
                declaration: publication.declaration,
                snapshot: try XCTUnwrap(publication.publisher.visible))
        }
        return try FinalReplacementHTTPFixture(
            publication: XCTUnwrap(box.value), server: server)
    }

    func releasePreparationEvidence() {
        ownedEvidenceSource?.retirePreparation()
        ownedEvidenceSource = nil
    }

    func rotatePreparationHistory() throws {
        evidenceSource.retirePreparation()
        ownedEvidenceSource = try .make(server: server)
        XCTAssertTrue(evidenceSource.preparationOwner.isHistoryActive)
    }

    func serveInitialSelection() async throws {
        let snapshot = try XCTUnwrap(publication.publisher.visible)
        var urls = [itemURL]
        let playlist = try XCTUnwrap(snapshot.media[2])
        urls += try (playlist.initializationResources + playlist.resources.reversed()).map {
            try XCTUnwrap(URL(string: server.path(for: $0),
                              relativeTo: server.baseURL)?.absoluteURL)
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for url in urls {
            let (body, response) = try await session.data(from: url)
            let http = try XCTUnwrap(response as? HTTPURLResponse)
            XCTAssertEqual(http.statusCode, 200)
            XCTAssertFalse(body.isEmpty)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            if server.currentAudioSelectionCapability(
                itemGeneration: itemGeneration,
                publicationSequence: publicationSequence)?.renditionIdentity == .init(rawValue: 2),
               let basis = server.preparationPublicationBasis(
                itemURL: itemURL, itemGeneration: itemGeneration,
                publicationSequence: publicationSequence,
                preparationOwner: evidenceSource.preparationOwner),
               basis.audioSelectionCapability?.renditionIdentity == .init(rawValue: 2) {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        print("REPLACEMENT_MEMBERSHIP_FAILURE \(server.preparationSelectionDiagnostics(publicationSequence: publicationSequence))")
        let selection = server.currentAudioSelectionCapability(
            itemGeneration: itemGeneration, publicationSequence: publicationSequence)
        let basis = server.preparationPublicationBasis(
            itemURL: itemURL, itemGeneration: itemGeneration,
            publicationSequence: publicationSequence, preparationOwner: evidenceSource.preparationOwner)
        let owner = evidenceSource.preparationOwner
        let bodies = (playlist.initializationResources + playlist.resources).prefix(16).map { key in
            let evidence = server.completedEvidence(for: key)
            return "\(key):complete=\(evidence?.isComplete ?? false),responses=\(evidence?.uniqueResponseCount ?? 0)"
        }
        print("REPLACEMENT_SELECTION_FAILURE generation=\(itemGeneration) sequence=\(publicationSequence) "
            + "visible=\(String(describing: publication.publisher.visible?.publicationSequence)) "
            + "selection=\(String(describing: selection?.renditionIdentity)) "
            + "basis=\(basis != nil) basisSelection=\(String(describing: basis?.audioSelectionCapability?.renditionIdentity)) "
            + "historyActive=\(owner.isHistoryActive) retired=\(owner.isRetired) frozen=\(owner.completionIsFrozen) "
            + "activeServer=\(FrozenPreparationOwner.activeHistoryServer === server) "
            + "phase=\(server.lifecyclePhase) facts=\(server.preparationHistoryFactCounts) "
            + "gets=\(server.acceptedGETSnapshot()) aac=\(server.aacHTTPMembershipSnapshots) "
            + "resources=\(PlaybackResourceContextLedger.shared.chargedBytes) bodies=\(bodies)")
        throw AVPlayerItemCoordinatorFailure.insufficientCoverage
    }

    func makeBundle(invocation: ControlTaskRegistry.BackendPrepareInvocation) throws
        -> AVPlayerItemReplacementBundle {
        let item = AVPlayerItemInstanceIdentity(
            outputLifecycleEpoch: invocation.outputLifecycleEpoch,
            itemGeneration: itemGeneration)
        return try LoopbackAVPlayerPreparationBundle(
            evidenceSource: evidenceSource, item: item,
            publicationSequence: publicationSequence).replacementBundle
    }

    func resourceBytes(_ key: HLSResourceKey) throws -> Data {
        let lease = try XCTUnwrap(publication.store.acquireResponse(
            key, token: server.sessionToken, now: 0))
        defer { publication.store.release(lease, now: 0) }
        return lease.withUnsafeBytes { Data($0) }
    }

    func shutdown() {
        _ = waitUntil(timeout: 2) {
            server.usage.connections == 0 && server.usage.activeResponses == 0
        }
        releasePreparationEvidence()
        let ticket = server.closeAdmission()
        try? server.drain(cleanupTicket: ticket)
        try? server.retire(cleanupTicket: ticket)
    }
}

final class FinalReplacementLockedHarness: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: FinalReplacementPublicationHarness?
    var value: FinalReplacementPublicationHarness? {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

final class FinalReplacementPublicationHarness: @unchecked Sendable {
    let store: SealedMediaStore
    let declaration: HLSItemDeclaration
    let publisher: HLSPublicationCoordinator
    let endpointAuthority: AACEffectiveEndpointAuthority

    init(loopbackSession: LoopbackSessionToken,
         seed: Task21RealAACSeed,
         itemGeneration: UInt64 = 20) throws {
        endpointAuthority = seed.endpointAuthority
        store = SealedMediaStore(loopbackSession: loopbackSession,
                                 itemGeneration: itemGeneration)
        var declaration = try Task19.declaration(audioOnly: true)
        declaration.token = loopbackSession.value
        declaration.itemGeneration = itemGeneration
        self.declaration = declaration
        let candidate = try store.registerAudioCandidate(
            initialization: seed.initialization,
            proof: seed.proof,
            declaration: declaration)
        publisher = try HLSPublicationCoordinator(
            store: store,
            participants: [.init(
                initialization: seed.initialization,
                proof: seed.proof,
                relay: seed.relay,
                candidateTicket: candidate.ticket,
                candidate: candidate,
                aacTerminalBinding: seed.endpointAuthority.terminalBinding)],
            declaration: declaration,
            anchor: .init(mediaOrigin: Task19.time(0),
                          utcMilliseconds: 1_788_912_000_000))
        for (index, packet) in seed.packets.enumerated() {
            _ = try publisher.offer(packet.object, receipt: packet.receipt,
                                    relay: packet.relay,
                                    ticket: publisher.ticket,
                                    now: index >= 6 ? 1_000_000_000 : 0)
        }
        var now: Int64 = 1_000_000_000
        for _ in 0..<8 where publisher.visible?.media.values.allSatisfy({
            $0.text.hasSuffix("#EXT-X-ENDLIST\n")
        }) != true {
            _ = try publisher.publish(ticket: publisher.ticket,
                                      now: now, naturalEnd: true)
            now += 1_000_000_000
        }
        guard publisher.visible?.media.values.allSatisfy({
            $0.text.hasSuffix("#EXT-X-ENDLIST\n")
        }) == true else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
    }
}

/// Review2 的初始 publication 与 Registry output lifecycle 同源。视频、A/B 两个
/// AAC rendition 都来自真实 system writer，并各自携带 writer 私有 terminal binding；
/// preparation request 只能由该 server 的冻结快照生成，测试不再手写 codec 身份。
final class FinalReview2InitialPublicationHarness: @unchecked Sendable {
    let store: SealedMediaStore
    let declaration: HLSItemDeclaration
    let publisher: HLSPublicationCoordinator
    let audioEndpointAuthority: AACEffectiveEndpointAuthority
    let additionalAudioEndpointAuthority: AACEffectiveEndpointAuthority

    init(loopbackSession: LoopbackSessionToken, seed: Task21RealAVSeed) throws {
        guard let additional = seed.additionalAudio else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
        audioEndpointAuthority = seed.endpointAuthority
        additionalAudioEndpointAuthority = additional.endpointAuthority
        store = SealedMediaStore(loopbackSession: loopbackSession, itemGeneration: 19)
        declaration = HLSItemDeclaration(
            itemGeneration: 19,
            token: loopbackSession.value,
            video: .init(participantID: 1, codec: seed.videoCodec,
                width: Int(seed.videoDimensions.width),
                height: Int(seed.videoDimensions.height),
                frameRateMilli: 24_000, videoRange: "SDR",
                peakEnvelope: 81_600_000),
            audio: [
                .init(participantID: 2, renditionID: "aac-2", codec: .aac,
                    channels: 2, language: "en", score: 100,
                    peakEnvelope: 264_000),
                .init(participantID: 4, renditionID: "aac-6", codec: .aac,
                    channels: 6, language: "zh", score: 300,
                    peakEnvelope: 704_000),
            ])
        publisher = try HLSPublicationCoordinator(
            store: store,
            participants: [
                .init(initialization: seed.videoInitialization,
                    proof: seed.videoProof, relay: seed.videoRelay,
                    candidateTicket: nil),
                .init(initialization: seed.audioInitialization,
                    proof: seed.audioProof, relay: seed.audioRelay,
                    candidateTicket: nil,
                    aacTerminalBinding: seed.endpointAuthority.terminalBinding),
                .init(initialization: additional.initialization,
                    proof: additional.proof, relay: additional.relay,
                    candidateTicket: nil,
                    aacTerminalBinding: additional.endpointAuthority.terminalBinding),
            ],
            declaration: declaration,
            anchor: .init(mediaOrigin: seed.sourceOrigin,
                utcMilliseconds: 1_788_912_000_000))
        let packetSets = [seed.videoPackets, seed.audioPackets,
                          additional.packets]
        let maximumCount = packetSets.map(\.count).max() ?? 0
        for index in 0..<maximumCount {
            for packets in packetSets where packets.indices.contains(index) {
                let packet = packets[index]
                _ = try publisher.offer(packet.object, receipt: packet.receipt,
                    relay: packet.relay, ticket: publisher.ticket,
                    now: index >= 6 ? 1_000_000_000 : 0)
            }
        }
        guard let visible = publisher.visible,
              visible.media[2]?.resources.contains(
                seed.endpointAuthority.receipt.terminalMedia.key) == true,
              visible.media[4]?.resources.contains(
                additional.endpointAuthority.receipt.terminalMedia.key) == true else {
            throw AVPlayerItemCoordinatorFailure.insufficientCoverage
        }
    }
}

final class FinalReview2InitialHTTPFixture: @unchecked Sendable {
    let publication: FinalReview2InitialPublicationHarness
    let server: LoopbackHTTPServer
    let snapshot: HLSPublishedSnapshot

    private init(publication: FinalReview2InitialPublicationHarness,
                 server: LoopbackHTTPServer,
                 snapshot: HLSPublishedSnapshot) {
        self.publication = publication
        self.server = server
        self.snapshot = snapshot
    }

    static func start(outputLifecycleEpoch: OutputLifecycleEpoch) async throws
        -> FinalReview2InitialHTTPFixture {
        let encoded = try await Task21RealAACSeed.make(
            outputLifecycleEpoch: outputLifecycleEpoch)
        let surround = try await Task21RealAACSeed.make(
            outputLifecycleEpoch: outputLifecycleEpoch,
            layoutLabels: [.c, .l, .r, .ls, .rs, .lfe])
        let seed = try await Task21RealAVSeed.make(
            audio: encoded, additionalAudioSeed: surround,
            additionalAudioParticipantID: 4)
        let box = FinalReview2InitialLockedHarness()
        let server = try await LoopbackHTTPSessionFactory().startPreparingAsynchronously(
            itemGeneration: 19, now: { 0 }, logger: { _ in },
            responseFailure: { _, _ in }
        ) { token in
            let publication = try FinalReview2InitialPublicationHarness(
                loopbackSession: token, seed: seed)
            box.value = publication
            return LoopbackPreparedPublication(
                store: publication.store,
                declaration: publication.declaration,
                snapshot: try XCTUnwrap(publication.publisher.visible))
        }
        let publication = try XCTUnwrap(box.value)
        return FinalReview2InitialHTTPFixture(
            publication: publication, server: server,
            snapshot: try XCTUnwrap(publication.publisher.visible))
    }

    func resourceBytes(_ key: HLSResourceKey) throws -> Data {
        let lease = try XCTUnwrap(publication.store.acquireResponse(
            key, token: server.sessionToken, now: 0))
        defer { publication.store.release(lease, now: 0) }
        return lease.withUnsafeBytes { Data($0) }
    }

    func shutdown() {
        let ticket = server.closeAdmission()
        _ = waitUntil(timeout: 2) {
            server.usage.connections == 0 && server.usage.activeResponses == 0
        }
        try? server.drain(cleanupTicket: ticket)
        try? server.retire(cleanupTicket: ticket)
    }
}

final class FinalReview2InitialLockedHarness: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: FinalReview2InitialPublicationHarness?
    var value: FinalReview2InitialPublicationHarness? {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

/// The preparation owner settles only after the test explicitly releases it.
/// Task cancellation deliberately does not resume this single-waiter gate.
actor Task20StartupPreparationGate {
    private var isReleased = false
    private var waiter: CheckedContinuation<Void, Never>?

    func waitUntilReleased() async {
        guard !isReleased else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        isReleased = true
        waiter?.resume()
        waiter = nil
    }
}

final class Task20HTTPFixture: @unchecked Sendable {
    let task19: Task19Harness
    let server: LoopbackHTTPServer
    let token: String
    private var retainedEvidenceSource: LoopbackAVPlayerPreparationEvidenceSource?

    @discardableResult
    func beginPreparationHistory() throws -> LoopbackAVPlayerPreparationEvidenceSource {
        if let retainedEvidenceSource { return retainedEvidenceSource }
        let source = try LoopbackAVPlayerPreparationEvidenceSource.make(server: server)
        XCTAssertTrue(source.preparationOwner.isHistoryActive)
        retainedEvidenceSource = source
        return source
    }

    func retirePreparationHistory() {
        retainedEvidenceSource?.retirePreparation()
        retainedEvidenceSource = nil
    }

    private init(task19: Task19Harness, server: LoopbackHTTPServer, token: String) {
        self.task19 = task19
        self.server = server
        self.token = token
    }

    static func start(now: @escaping @Sendable () -> Int64 = { 0 },
                      logger: @escaping @Sendable (String) -> Void = { _ in },
                      responseFailure: @escaping @Sendable (HLSResourceKey, CompletedMediaEvidenceError) -> Void = { _, _ in },
                      testing: LoopbackHTTPTestingConfiguration? = nil,
                      audioCount: Int = 1,
                      terminalLogicalSequence: UInt64? = nil) async throws -> Task20HTTPFixture {
        let box = LockedHarness()
        let factory = testing.map { LoopbackHTTPSessionFactory(testing: $0) }
            ?? LoopbackHTTPSessionFactory()
        let server = try await factory.startPreparingAsynchronously(itemGeneration: 19, now: now,
            logger: logger, responseFailure: responseFailure) { token in
            let harness = try await Task19Harness(
                loopbackSession: token, audioCount: audioCount,
                terminalLogicalSequence: terminalLogicalSequence)
            try await harness.initial()
            box.value = harness
            var declaration = try Task19.declaration(audioCount: audioCount)
            declaration.token = token.value
            return LoopbackPreparedPublication(store: harness.store, declaration: declaration,
                snapshot: try XCTUnwrap(harness.publisher.visible))
        }
        guard let harness = box.value else { throw LoopbackHTTPServerError.invalidConfiguration }
        return Task20HTTPFixture(task19: harness, server: server, token: server.sessionToken)
    }

    func shutdown() {
        retirePreparationHistory()
        _ = waitUntil(timeout: 2) {
            server.usage.connections == 0 && server.usage.activeResponses == 0
        }
        let ticket = server.closeAdmission()
        try? server.drain(cleanupTicket: ticket)
        try? server.retire(cleanupTicket: ticket)
    }

    func resourceBytes(_ key: HLSResourceKey) throws -> Data {
        let lease = try XCTUnwrap(storeLease(key))
        defer { task19.store.release(lease, now: 0) }
        return lease.withUnsafeBytes { Data($0) }
    }

    private func storeLease(_ key: HLSResourceKey) throws -> HLSMediaResponseLease? {
        try task19.store.acquireResponse(key, token: token, now: 0)
    }
}

final class LockedHarness: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Task19Harness?
    var value: Task19Harness? {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

final class LoopbackStartupTailTestGate: @unchecked Sendable {
    private let lock = NSLock()
    private let holdBeforeStart: Bool
    private weak var server: LoopbackHTTPServer?
    private weak var probe: NWConnection?
    private var start: (@Sendable () -> Void)?
    private var terminal: (@Sendable () -> Void)?
    private var released = false, listenerStopped = false, probeStartedValue = false
    init(holdBeforeStart: Bool) { self.holdBeforeStart = holdBeforeStart }
    var hasDeferredStart: Bool { lock.withLock { start != nil } }
    var hasDeferredTerminalTail: Bool { lock.withLock { terminal != nil } }
    var listenerDidTerminate: Bool { lock.withLock { listenerStopped } }
    var probeDidStart: Bool { lock.withLock { probeStartedValue } }
    var serverAlive: Bool { lock.withLock { server != nil } }
    var probeAlive: Bool { lock.withLock { probe != nil } }
    var serverConnectionCount: Int {
        let original = lock.withLock { server }
        return original?.usage.connections ?? 0
    }
    var retainedParserBytes: Int {
        let original = lock.withLock { server }
        return original?.usage.parserAndStagingBytes ?? 0
    }
    func listenerTerminated() { lock.withLock { listenerStopped = true } }
    func probeStarted() { lock.withLock { probeStartedValue = true } }
    func install(server: LoopbackHTTPServer, probe: NWConnection, start: @escaping @Sendable () -> Void) {
        let immediate = lock.withLock {
            self.server = server; self.probe = probe
            guard holdBeforeStart, !released else { return true }
            self.start = start; return false
        }
        if immediate { start() }
    }
    func installTerminalTail(_ finish: @escaping @Sendable () -> Void) {
        let immediate = lock.withLock {
            guard !holdBeforeStart, !released, terminal == nil else { return true }
            terminal = finish; return false
        }
        if immediate { finish() }
    }
    func releaseAll() {
        let pending = lock.withLock {
            released = true
            let result = (start, terminal)
            start = nil; terminal = nil
            return result
        }
        pending.0?(); pending.1?()
    }
}

final class LockedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Int64
    init(_ value: Int64) { storage = value }
    var value: Int64 {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

final class LockedOptionalServer: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: LoopbackHTTPServer?
    var value: LoopbackHTTPServer? {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

final class LockedEvidenceFailures: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(HLSResourceKey, CompletedMediaEvidenceError)] = []
    var values: [(HLSResourceKey, CompletedMediaEvidenceError)] { lock.withLock { storage } }
    func append(_ value: (HLSResourceKey, CompletedMediaEvidenceError)) {
        lock.withLock { storage.append(value) }
    }
}

final class ConnectedSocket {
    private var descriptor: Int32
    init(port: UInt16) throws {
        descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.ENOTSOCK) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            Darwin.close(descriptor)
            descriptor = -1
            throw POSIXError(.ECONNREFUSED)
        }
    }
    func sendOnly(_ request: String) throws {
        let sent = request.withCString { Darwin.send(descriptor, $0, strlen($0), 0) }
        guard sent == request.utf8.count else { throw POSIXError(.EIO) }
    }

    func receiveReply() throws -> HTTPReply {
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) {
            setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, $0,
                       socklen_t(MemoryLayout<timeval>.size))
        }
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count > 0 {
                received.append(contentsOf: buffer.prefix(count))
                continue
            }
            if count == 0 { break }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return try HTTPReply(received)
    }

    func reset() {
        guard descriptor >= 0 else { return }
        var option = linger(l_onoff: 1, l_linger: 0)
        _ = withUnsafePointer(to: &option) {
            setsockopt(descriptor, SOL_SOCKET, SO_LINGER, $0,
                       socklen_t(MemoryLayout<linger>.size))
        }
        Darwin.close(descriptor)
        descriptor = -1
    }

    func sendAndReset(_ request: String) throws {
        try sendOnly(request)
        reset()
    }

    func kernelEndpoints() throws -> (
        peerFamily: Int32, peerAddress: String, peerPort: UInt16,
        localFamily: Int32, localAddress: String, localPort: UInt16
    ) {
        let peer = try endpoint(getpeername)
        let local = try endpoint(getsockname)
        return (peer.family, peer.address, peer.port,
                local.family, local.address, local.port)
    }

    private func endpoint(_ query: (Int32, UnsafeMutablePointer<sockaddr>,
                                    UnsafeMutablePointer<socklen_t>) -> Int32) throws
        -> (family: Int32, address: String, port: UInt16) {
        var value = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &value) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                query(descriptor, $0, &length)
            }
        }
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var address = value.sin_addr
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &text, socklen_t(text.count)) != nil else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let addressBytes = text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return (Int32(value.sin_family), String(decoding: addressBytes, as: UTF8.self),
                UInt16(bigEndian: value.sin_port))
    }

    deinit { if descriptor >= 0 { Darwin.close(descriptor) } }
}

private func waitUntil(timeout: TimeInterval = 2,
                       condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if condition() { return true }
        RunLoop.current.run(until: Date().addingTimeInterval(0.005))
    } while Date() < deadline
    return condition()
}

/// One real submitted CMBlockBuffer alias, released only at the test's controlled boundary.
/// It owns neither a writer nor a sample/submission container and returns no synthetic credit.
final class Task21HeldCompressedInputAlias: @unchecked Sendable {
    private let lock = NSLock()
    private var backing: CMBlockBuffer?
    private var captured = false
    private var started = false
    private var returned = false
    var isHoldingAlias: Bool { lock.withLock { backing != nil } }
    var shutdownStarted: Bool { lock.withLock { started } }
    var shutdownReturned: Bool { lock.withLock { returned } }
    func retainFirst(_ block: CMBlockBuffer) {
        lock.withLock {
            guard !captured else { return }
            captured = true
            backing = block
        }
    }
    func recordShutdownStart() { lock.withLock { started = true } }
    func recordShutdownReturn() { lock.withLock { returned = true } }
    func release() {
        let old = lock.withLock { () -> CMBlockBuffer? in
            defer { backing = nil }
            return backing
        }
        withExtendedLifetime(old) {}
    }
}
