// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Darwin
import Foundation
import Network
import XCTest
@testable import VPlayerPlayback

final class HLSProxyBackpressureTests: XCTestCase {
    func testFixedWindowAndFinalDataAliasKeepTheirPrepaidLease() throws {
        let budget = try HLSProxyBudget()
        let transfer = try budget.admitTransfer()
        try withExtendedLifetime(transfer) {
            let baseline = budget.usage.bytes
            var window: HLSProxyBudget.ReadWindow? = .init(envelope: try transfer.reserveBodyEnvelope())
            let size = try XCTUnwrap(window).capacity
            for index in 0..<size { window?.store(UInt8(truncatingIfNeeded: index), at: index) }
            var bytes: Data? = try XCTUnwrap(window).borrow(count: size).makeData()
            XCTAssertEqual(bytes?.count, size)
            XCTAssertEqual(bytes?.last, UInt8(truncatingIfNeeded: size - 1))
            var physicalAlias = bytes
            bytes = nil; window = nil
            XCTAssertEqual(budget.usage.bytes, baseline + 2 * size)
            withExtendedLifetime(physicalAlias) {}
            physicalAlias = nil
            XCTAssertEqual(budget.usage.bytes, baseline)
        }
    }

    func testTinyFinalBorrowCanReleaseBeforeWaitRegistrationAndReuse() async throws {
        let budget = try HLSProxyBudget()
        let transfer = try budget.admitTransfer()
        let window = HLSProxyBudget.ReadWindow(envelope: try transfer.reserveBodyEnvelope())
        for value in [UInt8(0x47), UInt8(0x48)] {
            window.store(value, at: 0)
            let borrow = window.borrow(count: 1)
            var bytes: Data? = borrow.makeData()
            XCTAssertEqual(bytes, Data([value]))
            bytes = nil
            await borrow.waitForRelease()
        }
    }

    func testRingPublishesShortPrefixAndProtectsBorrowedCellsUntilRelease() async throws {
        let budget = try HLSProxyBudget()
        let transfer = try budget.admitTransfer()
        let pipe = HLSProxyBudget.BytePipe(envelope: try transfer.reserveBodyEnvelope())
        let prefixCount = 188
        for index in 0..<prefixCount { try pipe.publish(UInt8(truncatingIfNeeded: index), at: UInt64(index)) }
        let firstValue = try await pipe.nextSpan(at: 0)
        let first = try XCTUnwrap(firstValue)
        XCTAssertEqual(first.offset, 0); XCTAssertEqual(first.count, prefixCount)
        let borrow = pipe.window.borrow(offset: first.offset, count: first.count)
        var bytes: Data? = borrow.makeData()
        var nativeAlias = bytes
        bytes = nil
        for index in prefixCount..<pipe.window.capacity {
            try pipe.publish(UInt8(truncatingIfNeeded: index), at: UInt64(index))
        }
        XCTAssertTrue(pipe.isFull(at: UInt64(pipe.window.capacity)))
        XCTAssertEqual(nativeAlias, Data((0..<prefixCount).map { UInt8(truncatingIfNeeded: $0) }))
        let released = Task { await borrow.waitForRelease() }
        await Task.yield()
        nativeAlias = nil
        await released.value
        pipe.releaseThrough(UInt64(prefixCount))
        XCTAssertFalse(pipe.isFull(at: UInt64(pipe.window.capacity)))
        try pipe.publish(0xAA, at: UInt64(pipe.window.capacity))
        pipe.finish(.success(()))
        let restValue = try await pipe.nextSpan(at: UInt64(prefixCount))
        let rest = try XCTUnwrap(restValue)
        XCTAssertEqual(rest.offset, prefixCount)
        XCTAssertEqual(rest.count, pipe.window.capacity - prefixCount)
        pipe.releaseThrough(UInt64(pipe.window.capacity))
        let wrappedValue = try await pipe.nextSpan(at: UInt64(pipe.window.capacity))
        let wrapped = try XCTUnwrap(wrappedValue)
        XCTAssertEqual(wrapped.offset, 0); XCTAssertEqual(wrapped.count, 1)
        pipe.releaseThrough(UInt64(pipe.window.capacity + 1))
        let end = try await pipe.nextSpan(at: UInt64(pipe.window.capacity + 1))
        XCTAssertNil(end)
    }

    func testBytePipeChunkPublishHandlesWrapAroundAndPartialCapacity() async throws {
        let budget = try HLSProxyBudget()
        let transfer = try budget.admitTransfer()
        let pipe = HLSProxyBudget.BytePipe(envelope: try transfer.reserveBodyEnvelope())
        let capacity = pipe.window.capacity

        // Fill near the end of the ring so the next chunk wraps across offset 0.
        let initialCount = capacity - 64
        let initial = Data((0..<initialCount).map { UInt8(truncatingIfNeeded: $0) })
        let writtenInitial = try pipe.publish(contentsOf: initial, at: 0)
        XCTAssertEqual(writtenInitial, initialCount)
        let firstSpanRaw = try await pipe.nextSpan(at: 0)
        let firstSpan = try XCTUnwrap(firstSpanRaw)
        XCTAssertEqual(firstSpan.offset, 0)
        XCTAssertEqual(firstSpan.count, initialCount)
        pipe.releaseThrough(UInt64(initialCount))

        // Write a 256-byte chunk that wraps around the ring boundary (64 bytes tail + 192 bytes head).
        let wrapped = Data((0..<256).map { UInt8(truncatingIfNeeded: $0 &+ 17) })
        let writtenWrapped = try pipe.publish(contentsOf: wrapped, at: UInt64(initialCount))
        XCTAssertEqual(writtenWrapped, 256)

        // Attempt to publish a chunk larger than remaining capacity: must copy only available space.
        let oversized = Data(repeating: 0x5A, count: capacity)
        let expectedSpace = capacity - 256
        let partialWritten = try pipe.publish(contentsOf: oversized, at: UInt64(initialCount + 256))
        XCTAssertEqual(partialWritten, expectedSpace)
        XCTAssertTrue(pipe.isFull(at: UInt64(initialCount + 256 + partialWritten)))

        // Read back the wrapped 256 bytes and verify byte-exact contents across both spans.
        var reconstructed = Data()
        var cursor = UInt64(initialCount)
        while reconstructed.count < 256 {
            let spanRaw = try await pipe.nextSpan(at: cursor)
            let span = try XCTUnwrap(spanRaw)
            let take = min(span.count, 256 - reconstructed.count)
            let borrow = pipe.window.borrow(offset: span.offset, count: take)
            reconstructed.append(borrow.makeData())
            await borrow.waitForRelease()
            cursor += UInt64(take)
            pipe.releaseThrough(cursor)
        }
        XCTAssertEqual(reconstructed, wrapped)
    }

    func testRingAbortWakesBothDirectionsWithoutTreatingBufferedBytesAsSuccess() async throws {
        let budget = try HLSProxyBudget()
        let transfer = try budget.admitTransfer()
        let empty = HLSProxyBudget.BytePipe(envelope: try transfer.reserveBodyEnvelope())
        let waitingReader = Task { try await empty.nextSpan(at: 0) }
        await Task.yield()
        empty.abort(CancellationError())
        do { _ = try await waitingReader.value; XCTFail("Abort must not look like EOF") }
        catch { XCTAssertTrue(error is CancellationError) }
        let full = HLSProxyBudget.BytePipe(envelope: try transfer.reserveBodyEnvelope())
        for index in 0..<full.window.capacity { try full.publish(0x47, at: UInt64(index)) }
        let waitingWriter = Task { try await full.waitForSpace(at: UInt64(full.window.capacity)) }
        await Task.yield()
        full.abort(CancellationError())
        do { try await waitingWriter.value; XCTFail("Abort wake must not manufacture write credit") }
        catch { XCTAssertTrue(error is CancellationError) }
        do { _ = try await full.nextSpan(at: 0); XCTFail("Abort must not drain a successful body") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testUnknownAndLargeResponseWindowsShareExistingDomainAndTransferCaps() throws {
        let budget = try HLSProxyBudget()
        let baseline = budget.usage.bytes
        var transfers: [HLSProxyBudget.Lease] = []
        var envelopes: [HLSProxyBudget.BodyEnvelope] = []
        for _ in 0..<8 {
            let transfer = try budget.admitTransfer()
            transfers.append(transfer)
            let envelope = try transfer.reserveBodyEnvelope()
            envelopes.append(envelope)
            XCTAssertEqual(envelope.maximumWindowBytes, 32 * 1_024)
        }
        XCTAssertEqual(HLSProxyBudget.domainBytes, 32 * 1_024 * 1_024)
        XCTAssertEqual(HLSProxyBudget.maximumTransfers, 8)
        XCTAssertEqual(HLSProxyBudget.maximumConnections, 16)
        XCTAssertEqual(budget.usage.bytes, baseline + 8 * (512 * 1_024 + 2 * HLSProxyBudget.transferBufferBytes))
        XCTAssertLessThanOrEqual(budget.usage.bytes, HLSProxyBudget.domainBytes)
        XCTAssertThrowsError(try budget.admitTransfer())
        envelopes.removeAll(); transfers.removeAll()
        XCTAssertEqual(budget.usage.bytes, baseline)
        XCTAssertEqual(budget.usage.transfers, 0)
    }

    func testBodyWindowFailsBeforeAdmissionWhenSharedDomainCannotPay() throws {
        let budget = try HLSProxyBudget()
        let transfer = try budget.admitTransfer()
        let remaining = HLSProxyBudget.domainBytes - budget.usage.bytes
        let occupied = try budget.reserve(bytes: remaining - 2 * HLSProxyBudget.transferBufferBytes + 1)
        try withExtendedLifetime((transfer, occupied)) {
            let before = budget.usage.bytes
            XCTAssertThrowsError(try transfer.reserveBodyEnvelope())
            XCTAssertEqual(budget.usage.bytes, before)
            XCTAssertEqual(budget.usage.transfers, 1)
        }
    }

    func testCancellationBeforeRunCannotCreateAReadWindowOrUpstreamTask() async throws {
        let context = try sourceContext()
        let source = ResolvedPlaybackSource(context: context, responseURL: context.entryURL,
            generation: 1, topology: .media(Data([0x47])))
        let budget = try HLSProxyBudget()
        let registry = try HLSProxyResourceRegistry(source: source, budget: budget)
        let path = try registry.register(url: context.entryURL, kind: .segment, mediaType: .transportStream)
        let io = HLSProxyIOCounters()
        let connection = HLSProxyConnection(connection: NWConnection(host: "127.0.0.1", port: 9, using: .tcp),
            lease: try budget.admitConnection(), io: io)
        let upstream = HLSProxyUpstream(resource: try registry.lease(path: path), method: .get,
            range: nil, connection: connection, transfer: try budget.admitTransfer())
        upstream.cancel()
        let baseline = budget.usage.bytes
        do { try await upstream.run(); XCTFail("Cancelled operation must not begin") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(io.snapshot.readWindows, 0)
        XCTAssertEqual(io.snapshot.peakReadWindows, 0)
        XCTAssertEqual(io.snapshot.pendingSendAliases, 0)
        XCTAssertEqual(budget.usage.bytes, baseline)
    }

    func testCancellationWhileWaitingForHeadersAndNextByteJoinsRealTasks() async throws {
        for withholdHeaders in [true, false] {
            let block = Data(repeating: 0x47, count: 512 * 1_024)
            let prefixCount = 188
            try await withOrdinaryProxy(resource: .init(data: block, contentType: "video/mp2t",
                omitContentLength: !withholdHeaders, withholdResponse: withholdHeaders,
                pauseAfterBodyBytes: withholdHeaders ? nil : prefixCount)) { proxy, origin in
                let reader = SlowProxySocket()
                var failure: (any Error)?
                do {
                    try await reader.start(proxy.itemURL)
                    let deadline = ContinuousClock.now + .seconds(5)
                    func reachedCancellationPoint() -> Bool {
                        if withholdHeaders { return origin.requestCount > 0 }
                        let observed = proxy.observedIO
                        return origin.pausedBodyCount == 1 && observed.activeUpstreamReaders == 1 &&
                            observed.deliveredBodyBytes == Int64(prefixCount) && observed.pendingSendAliases == 0
                    }
                    while !reachedCancellationPoint(), ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    let observed = proxy.observedIO
                    XCTAssertTrue(reachedCancellationPoint(),
                        "Cancellation point missing: headers-held=\(withholdHeaders) requests=\(origin.requestCount) " +
                        "paused=\(origin.pausedBodyCount) readers=\(observed.activeUpstreamReaders) " +
                        "delivered=\(observed.deliveredBodyBytes) send=\(observed.pendingSendAliases)")
                    XCTAssertEqual(observed.readWindows, 1)
                    if !withholdHeaders {
                        // The real reader has consumed a prefix and is waiting
                        // for more while the origin deliberately holds the body.
                        // Do not assume bytes(for:) exposes an empty first-next
                        // scope merely because the origin sent response headers.
                        XCTAssertEqual(observed.activeUpstreamReaders, 1)
                        XCTAssertEqual(observed.deliveredBodyBytes, Int64(prefixCount))
                        XCTAssertEqual(origin.pausedBodyCount, 1)
                    }
                    let joined = await proxy.retire()
                    XCTAssertTrue(joined)
                    XCTAssertEqual(proxy.observedIO.readWindows, 0)
                    XCTAssertEqual(proxy.observedIO.activeUpstreamReaders, 0)
                    XCTAssertEqual(proxy.observedIO.pendingSendAliases, 0)
                } catch { failure = error }
                await reader.close()
                if let failure { throw failure }
            }
        }
    }

    func testUnknownLengthShortChunksDeliverProgressBeforeOriginEOF() async throws {
        let block = Data(repeating: 0x47, count: 512 * 1_024)
        try await withOrdinaryProxy(resource: .init(data: block, contentType: "video/mp2t",
            omitContentLength: true, chunkBytes: 64, chunkDelay: 0.125)) { proxy, _ in
            // Ordinary 512 B/s progress. Filling the whole app window would take
            // 64 seconds and hit the existing 30-second connection deadline.
            let client = URLSession(configuration: .ephemeral)
            let observation = ProxyFirstByteObservation()
            let read = Task {
                let (bytes, response) = try await client.bytes(from: proxy.itemURL)
                let http = try XCTUnwrap(response as? HTTPURLResponse)
                XCTAssertEqual(http.statusCode, 200)
                // URLSession exposes a decoded-body view. Wire framing is
                // asserted by the separate raw-socket test below.
                print("PROXY_HTTP_API transfer-encoding=\(http.value(forHTTPHeaderField: "Transfer-Encoding") ?? "none")")
                var iterator = bytes.makeAsyncIterator()
                if let byte = try await iterator.next() { observation.record(byte) }
                bytes.task.cancel()
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while observation.first == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            let first = observation.first
            read.cancel(); client.invalidateAndCancel()
            _ = await read.result
            XCTAssertEqual(first, 0x47, "A live response must make progress without EOF or a full read window")
            XCTAssertLessThan(proxy.observedIO.deliveredBodyBytes, Int64(block.count))
        }
    }

    func testShortUnknownLengthPrefixArrivesBeforeHeldOriginIsReleased() async throws {
        let media = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "progressive-h264-aac", withExtension: "ts")))
        let prefixCount = 7
        try await withOrdinaryProxy(resource: .init(data: media, contentType: "video/mp2t",
            omitContentLength: true, pauseAfterBodyBytes: prefixCount)) { proxy, origin in
            let client = URLSession(configuration: .ephemeral)
            defer { client.invalidateAndCancel() }
            let prefix = ProxyFirstByteObservation()
            let read = Task { () async throws -> (Int, Bool) in
                let (bytes, _) = try await client.bytes(from: proxy.itemURL)
                var index = 0, matches = true
                for try await byte in bytes {
                    if index >= media.count || byte != media[index] { matches = false }
                    index += 1
                    if index == prefixCount { prefix.record(1) }
                }
                return (index, matches)
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while prefix.first == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            let arrivedWhileHeld = prefix.first != nil
            XCTAssertEqual(origin.pausedBodyCount, 1)
            XCTAssertTrue(arrivedWhileHeld, "The entire short prefix must arrive with no next byte or EOF")
            origin.resumePausedBodies()
            let result = await read.result
            read.cancel()
            switch result {
            case let .success(value): XCTAssertEqual(value.0, media.count); XCTAssertTrue(value.1)
            case let .failure(error): throw error
            }
        }
    }

    func testMultiMegabyteBodyRemainsByteExactWithOneFixedRing() async throws {
        let media = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "progressive-h264-aac", withExtension: "ts")))
        var expected = Data(capacity: media.count * 4)
        for _ in 0..<4 { expected.append(media) }
        XCTAssertGreaterThan(expected.count, 2 * 1_024 * 1_024)
        try await withOrdinaryProxy(resource: .init(data: media, contentType: "video/mp2t", repetitions: 4)) { proxy, _ in
            let client = URLSession(configuration: .ephemeral)
            defer { client.invalidateAndCancel() }
            let before = try ProxyTransferMeasurement.sample()
            let result = try await client.data(from: proxy.itemURL)
            let after = try ProxyTransferMeasurement.sample()
            XCTAssertEqual((result.1 as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(result.0, expected)
            XCTAssertEqual(proxy.observedIO.peakReadWindowBytes, HLSProxyBudget.transferBufferBytes)
            XCTAssertEqual(proxy.observedIO.peakReadWindows, 1)
            print("PROXY_ASYNC_BYTES stage=complete response-bytes=\(expected.count) " +
                "process-cpu-seconds=\(after.cpu - before.cpu) footprint-before=\(before.footprint) " +
                "footprint-after=\(after.footprint) upstream-received=\(proxy.observedIO.upstreamReceivedBytes) " +
                "app-delivered=\(proxy.observedIO.deliveredBodyBytes) body-spans=\(proxy.observedIO.bodySpans) " +
                "span-min=\(proxy.observedIO.smallestBodySpanBytes) span-max=\(proxy.observedIO.largestBodySpanBytes) " +
                "includes-origin-and-client=true")
        }
    }

    func testUnknownLengthBodyAndHEADAndRangeErrorRemainByteExact() async throws {
        let media = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "progressive-h264-aac", withExtension: "ts")))
        let errorBody = Data("Range unavailable.".utf8)
        try await withOrdinaryProxy(resource: .init(data: media, contentType: "video/mp2t",
            rangeErrorBody: errorBody, omitContentLength: true)) { proxy, _ in
            let client = URLSession(configuration: .ephemeral)
            defer { client.invalidateAndCancel() }
            let result = try await client.data(from: proxy.itemURL)
            XCTAssertEqual((result.1 as? HTTPURLResponse)?.statusCode, 200)
            // tvOS 27 reported Identity here; this metadata is not used as a
            // substitute for observing the proxy's raw HTTP chunk framing.
            print("PROXY_HTTP_API transfer-encoding=\((result.1 as? HTTPURLResponse)?.value(forHTTPHeaderField: "Transfer-Encoding") ?? "none")")
            XCTAssertEqual(result.0, media)
            var head = URLRequest(url: proxy.itemURL); head.httpMethod = "HEAD"
            let headed = try await client.data(for: head)
            XCTAssertEqual((headed.1 as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertTrue(headed.0.isEmpty)
            var range = URLRequest(url: proxy.itemURL)
            range.setValue("bytes=\(media.count)-", forHTTPHeaderField: "Range")
            let unsatisfied = try await client.data(for: range)
            XCTAssertEqual((unsatisfied.1 as? HTTPURLResponse)?.statusCode, 416)
            XCTAssertEqual((unsatisfied.1 as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range"), "bytes */\(media.count)")
            XCTAssertEqual(unsatisfied.0, errorBody)
        }
    }

    func testRawWireOracleDecodesOrdinarySplitPayloadAndTerminal() throws {
        let wire = Data(("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" +
            "2\r\nAB\r\n3\r\nCDE\r\n0\r\n\r\n").utf8)
        let response = try ProxyRawChunkedResponse(wire, maximumPayloadBytes: 5)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.headers["transfer-encoding"], "chunked")
        XCTAssertEqual(response.payload, Data("ABCDE".utf8))
        XCTAssertEqual(response.chunks, 2)
    }

    func testUnknownLengthRawWireUsesExactChunkFramingAndPayload() async throws {
        let media = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "progressive-h264-aac", withExtension: "ts")))
        let payload = Data(media.prefix(2 * 32 * 1_024 + 7))
        try await withOrdinaryProxy(resource: .init(data: payload, contentType: "video/mp2t",
            omitContentLength: true)) { proxy, _ in
            let reader = SlowProxySocket()
            var result: Result<Data, any Error>
            do {
                try await reader.start(proxy.itemURL)
                // Even one-byte chunks fit: 6 encoded bytes per payload byte,
                // plus a bounded header and the terminal zero chunk.
                result = .success(try await reader.readToEnd(maximumBytes: 8 * payload.count + 16 * 1_024))
            } catch { result = .failure(error) }
            await reader.close()
            let raw = try result.get()
            let response = try ProxyRawChunkedResponse(raw, maximumPayloadBytes: payload.count)
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(response.headers["transfer-encoding"]?.lowercased(), "chunked")
            XCTAssertNil(response.headers["content-length"])
            XCTAssertEqual(response.payload, payload)
            XCTAssertGreaterThan(response.chunks, 0)
            print("PROXY_HTTP_WIRE transfer-encoding=chunked payload-bytes=\(response.payload.count) chunks=\(response.chunks) terminal-zero=true")
        }
    }

    private func withOrdinaryProxy(resource: NativeHLSHTTPFixture.Resource,
        operation: (HLSProxySession, NativeHLSHTTPFixture) async throws -> Void) async throws {
        let origin = try NativeHLSHTTPFixture(resources: ["/media.ts": resource])
        let context = try sourceContext(url: origin.url("media.ts"))
        let transport = SourceTestTransport(responses: [context.entryURL: .init(responseURL: context.entryURL,
            data: Data(resource.data.prefix(188)), completeness: .prefix)])
        let resolver = URLSessionPlaybackSourceResolver(transport: transport)
        let source = try await resolver.resolve(context, reason: .initial)
        let owner = try XCTUnwrap(context.owner)
        let proxy = try await HLSByteProxy.start(source: source,
            lifecycle: .init(backendIdentity: owner.backendIdentity, outputNonce: owner.outputLifecycleNonce), resolver: resolver)
        var failure: (any Error)?
        do { try await operation(proxy, origin) } catch { failure = error }
        await resolver.invalidate()
        let joined = await proxy.retire()
        await origin.close()
        XCTAssertTrue(joined)
        XCTAssertEqual(proxy.admissionUsage.bytes, 128 * 1_024)
        XCTAssertEqual(proxy.admissionUsage.transfers, 0)
        XCTAssertEqual(proxy.admissionUsage.connections, 0)
        XCTAssertEqual(proxy.observedIO.readWindows, 0)
        XCTAssertEqual(proxy.observedIO.pendingSendAliases, 0)
        if let failure { throw failure }
    }

    func testOrdinaryLargeRangedResponseRemainsByteExactAndReleasesBodyEnvelope() async throws {
        let media = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "progressive-h264-aac", withExtension: "ts")))
        XCTAssertGreaterThan(media.count, 393_216)
        let origin = try NativeHLSHTTPFixture(resources: [
            "/media.ts": .init(data: media, contentType: "video/mp2t")], credential: "ordinary proxy fixture")
        let context = try sourceContext(url: origin.url("media.ts"), attributes: ["Authorization": "ordinary proxy fixture"])
        let transport = SourceTestTransport(responses: [context.entryURL: .init(responseURL: context.entryURL,
            data: Data(media.prefix(188)), completeness: .prefix)])
        let resolver = URLSessionPlaybackSourceResolver(transport: transport)
        let source = try await resolver.resolve(context, reason: .initial)
        let owner = try XCTUnwrap(context.owner)
        let proxy = try await HLSByteProxy.start(source: source,
            lifecycle: .init(backendIdentity: owner.backendIdentity, outputNonce: owner.outputLifecycleNonce), resolver: resolver)
        let client = URLSession(configuration: .ephemeral)
        var failure: (any Error)?
        do {
            var request = URLRequest(url: proxy.itemURL)
            request.setValue("bytes=0-", forHTTPHeaderField: "Range")
            let result = try await client.data(for: request)
            let response = try XCTUnwrap(result.1 as? HTTPURLResponse)
            XCTAssertEqual(response.statusCode, 206)
            XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Range"), "bytes 0-\(media.count - 1)/\(media.count)")
            XCTAssertEqual(result.0, media)
            XCTAssertEqual(proxy.observedIO.peakReadWindows, 1)
            XCTAssertLessThanOrEqual(proxy.observedIO.peakReadWindowBytes, media.count)
            XCTAssertEqual(origin.deniedCount, 0)
        } catch { failure = error }
        client.invalidateAndCancel()
        await resolver.invalidate()
        let joined = await proxy.retire()
        await origin.close()
        XCTAssertTrue(joined)
        XCTAssertEqual(proxy.admissionUsage.bytes, 128 * 1_024)
        XCTAssertEqual(proxy.admissionUsage.transfers, 0)
        XCTAssertEqual(proxy.admissionUsage.connections, 0)
        XCTAssertEqual(proxy.observedIO.readWindows, 0)
        XCTAssertEqual(proxy.observedIO.pendingSendAliases, 0)
        if let failure { throw failure }
    }

    func testInterruptedKnownLengthOriginReleasesBodyEnvelopeAfterFailedRead() async throws {
        let media = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "progressive-h264-aac", withExtension: "ts")))
        let origin = try NativeHLSHTTPFixture(resources: ["/media.ts": .init(data: media,
            contentType: "video/mp2t", disconnectAfterBodyBytes: 64 * 1_024)])
        let context = try sourceContext(url: origin.url("media.ts"))
        let transport = SourceTestTransport(responses: [context.entryURL: .init(responseURL: context.entryURL,
            data: Data(media.prefix(188)), completeness: .prefix)])
        let resolver = URLSessionPlaybackSourceResolver(transport: transport)
        let source = try await resolver.resolve(context, reason: .initial)
        let owner = try XCTUnwrap(context.owner)
        let proxy = try await HLSByteProxy.start(source: source,
            lifecycle: .init(backendIdentity: owner.backendIdentity, outputNonce: owner.outputLifecycleNonce), resolver: resolver)
        let client = URLSession(configuration: .ephemeral)
        var rejected = false
        do { _ = try await client.data(from: proxy.itemURL) } catch { rejected = true }
        client.invalidateAndCancel()
        await resolver.invalidate()
        let joined = await proxy.retire()
        await origin.close()
        XCTAssertTrue(rejected, "A truncated known-length upstream response must not appear complete")
        XCTAssertGreaterThan(origin.requestCount, 0)
        XCTAssertTrue(joined)
        XCTAssertEqual(proxy.admissionUsage.bytes, 128 * 1_024)
        XCTAssertEqual(proxy.admissionUsage.transfers, 0)
        XCTAssertEqual(proxy.admissionUsage.connections, 0)
        XCTAssertEqual(proxy.observedIO.readWindows, 0)
        XCTAssertEqual(proxy.observedIO.readWindowBytes, 0)
        XCTAssertEqual(proxy.observedIO.pendingSendAliases, 0)
    }

    func testSlowNativeSocketReaderBackpressuresOneUpstreamCallbackAndCancellationJoins() async throws {
        // Virtual 32 MiB ordinary source from one 512 KiB block. The fixture sends
        // only one 32 KiB chunk at a time; it does not allocate a 32 MiB copy.
        let block = Data(repeating: 0x47, count: 512 * 1_024)
        let origin = try NativeHLSHTTPFixture(resources: ["/stream.ts": .init(data: block, contentType: "video/mp2t", repetitions: 64)])
        let context = try sourceContext(url: origin.url("stream.ts"))
        let transport = SourceTestTransport(responses: [context.entryURL: .init(responseURL: context.entryURL,
            data: Data(block.prefix(188)), completeness: .prefix)])
        let resolver = URLSessionPlaybackSourceResolver(transport: transport)
        let source = try await resolver.resolve(context, reason: .initial)
        let owner = try XCTUnwrap(context.owner)
        let proxy = try await HLSByteProxy.start(source: source,
            lifecycle: .init(backendIdentity: owner.backendIdentity, outputNonce: owner.outputLifecycleNonce), resolver: resolver)
        let reader = SlowProxySocket()
        let initialMeasurement = try ProxyTransferMeasurement.sample()
        var heldMeasurement: ProxyTransferMeasurement?
        var failure: (any Error)?
        do {
            try await reader.start(proxy.itemURL)
            let deadline = ContinuousClock.now + .seconds(5)
            var held: HLSProxyIOCounters.Snapshot?
            while ContinuousClock.now < deadline {
                let before = proxy.observedIO
                if before.suspendedReaders == 1, before.pendingSendAliases > 0 {
                    try await Task.sleep(for: .milliseconds(50))
                    let after = proxy.observedIO
                    if after.suspendedReaders == 1, after.pendingSendAliases > 0,
                       after.completedSends == before.completedSends { held = after; break }
                } else { try await Task.sleep(for: .milliseconds(10)) }
            }
            guard let observed = held else {
                let observed = proxy.observedIO
                XCTFail("No held proxy app window: peak=\(observed.peakReadWindowBytes) " +
                    "pending-send=\(observed.pendingSendAliases) suspended=\(observed.suspendedReaders) " +
                    "transfers=\(proxy.admissionUsage.transfers) origin-requests=\(origin.requestCount)")
                throw HLSSourceError.deadline
            }
            heldMeasurement = try ProxyTransferMeasurement.sample()
            print("PROXY_ASYNC_BYTES stage=held response-bytes=\(block.count * 64) " +
                "app-window=\(observed.readWindowBytes) native-send=\(observed.pendingSendAliases) " +
                "upstream-received=\(observed.upstreamReceivedBytes) app-delivered=\(observed.deliveredBodyBytes) " +
                "body-spans=\(observed.bodySpans) span-min=\(observed.smallestBodySpanBytes) span-max=\(observed.largestBodySpanBytes)")
            XCTAssertEqual(observed.readWindowBytes, HLSProxyBudget.transferBufferBytes)
            XCTAssertEqual(observed.readWindows, 1)
            XCTAssertEqual(observed.peakReadWindows, 1)
            XCTAssertGreaterThanOrEqual(proxy.admissionUsage.bytes, 2 * HLSProxyBudget.transferBufferBytes)
            XCTAssertEqual(observed.peakReadWindowBytes, HLSProxyBudget.transferBufferBytes)
            XCTAssertLessThanOrEqual(observed.peakPendingSendAliases, HLSProxyBudget.transferBufferBytes + 16 * 1_024)
            XCTAssertEqual(proxy.admissionUsage.transfers, 1)
            XCTAssertLessThanOrEqual(proxy.admissionUsage.bytes, HLSProxyBudget.domainBytes)
        } catch { failure = error }
        await reader.close()
        await resolver.invalidate()
        let joined = await proxy.retire()
        await origin.close()
        XCTAssertTrue(joined)
        XCTAssertEqual(proxy.admissionUsage.bytes, 128 * 1_024)
        XCTAssertEqual(proxy.admissionUsage.transfers, 0)
        XCTAssertEqual(proxy.admissionUsage.connections, 0)
        XCTAssertEqual(proxy.observedIO.readWindowBytes, 0)
        XCTAssertEqual(proxy.observedIO.readWindows, 0)
        XCTAssertEqual(proxy.observedIO.pendingSendAliases, 0)
        let finalMeasurement = try ProxyTransferMeasurement.sample()
        print("PROXY_ASYNC_BYTES stage=joined cpu-seconds=\(finalMeasurement.cpu - initialMeasurement.cpu) " +
            "footprint-before=\(initialMeasurement.footprint) footprint-held=\(heldMeasurement?.footprint ?? 0) " +
            "footprint-after=\(finalMeasurement.footprint) sdk-buffer-bound=unproven")
        // App window/lease assertions are strict; sampled process observations are not a hard SDK buffer bound.
        if let failure { throw failure }
    }

    func testUpstream401And403EmitUnauthorizedFailureCallbackAndReleaseEnvelope() async throws {
        for status in [401, 403] {
            let origin = try await ProxyEdgeOriginServer.start { _, _ in
                Data("HTTP/1.1 \(status) Denied\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            }
            let failures = ProxyBackpressureFailureRecorder()
            try await withEdgeProxy(url: origin.url("/protected.ts"), failure: failures.record) { proxy in
                let client = URLSession(configuration: .ephemeral)
                defer { client.invalidateAndCancel() }
                let result = try await client.data(from: proxy.itemURL)
                XCTAssertEqual((result.1 as? HTTPURLResponse)?.statusCode, 502)
                XCTAssertEqual(failures.values, [.unauthorized], "HTTP \(status) must map to .unauthorized callback")
            }
            await origin.close()
        }
    }

    func testUpstreamRedirectLimitCycleAndOversizedLocationAreRejected() async throws {
        let origin = try await ProxyEdgeOriginServer.start { path, port in
            if path.hasPrefix("/chain/") {
                let hop = Int(path.dropFirst("/chain/".count)) ?? 0
                if hop < 7 {
                    return Data("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(port)/chain/\(hop + 1)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                }
                return Data("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nDATA".utf8)
            }
            if path == "/cycle-a" {
                return Data("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(port)/cycle-b\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            }
            if path == "/cycle-b" {
                return Data("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(port)/cycle-a\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            }
            if path == "/huge-redirect" {
                let huge = String(repeating: "a", count: 8_200)
                return Data("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(port)/\(huge)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            }
            return Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        defer { Task { await origin.close() } }

        for path in ["/chain/0", "/cycle-a", "/huge-redirect"] {
            try await withEdgeProxy(url: origin.url(path)) { proxy in
                let client = URLSession(configuration: .ephemeral)
                defer { client.invalidateAndCancel() }
                let result = try await client.data(from: proxy.itemURL)
                XCTAssertEqual((result.1 as? HTTPURLResponse)?.statusCode, 502, "Invalid redirect scenario \(path) must fail with 502")
            }
        }
    }

    func testUpstreamInvalidContentRange206Mismatch416AndHEADNonEmptyBodyAreRejected() async throws {
        let origin = try await ProxyEdgeOriginServer.start { path, _ in
            switch path {
            case "/bad-206-range":
                return Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 2-11/100\r\nContent-Length: 10\r\nConnection: close\r\n\r\n0123456789".utf8)
            case "/bad-206-length":
                return Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-9/100\r\nContent-Length: 5\r\nConnection: close\r\n\r\n01234".utf8)
            case "/bad-416-syntax":
                return Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes 0-0/10\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            case "/bad-416-satisfied":
                return Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */100\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            case "/bad-head-body":
                return Data("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\nUNEXPECTED-HEAD-BODY".utf8)
            default:
                return Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            }
        }
        defer { Task { await origin.close() } }

        // 206 mismatched Content-Range, 206 Content-Length mismatch, 416 bad syntax, and 416 on satisfiable range.
        for path in ["/bad-206-range", "/bad-206-length", "/bad-416-syntax", "/bad-416-satisfied"] {
            try await withEdgeProxy(url: origin.url(path)) { proxy in
                let client = URLSession(configuration: .ephemeral)
                defer { client.invalidateAndCancel() }
                var req = URLRequest(url: proxy.itemURL)
                req.setValue("bytes=0-9", forHTTPHeaderField: "Range")
                let result = try await client.data(for: req)
                XCTAssertEqual((result.1 as? HTTPURLResponse)?.statusCode, 502, "Malformed upstream framing at \(path) must be rejected")
            }
        }

        // HEAD response with unexpected body bytes must abort transfer and release envelope cleanly.
        try await withEdgeProxy(url: origin.url("/bad-head-body")) { proxy in
            let client = URLSession(configuration: .ephemeral)
            defer { client.invalidateAndCancel() }
            var head = URLRequest(url: proxy.itemURL)
            head.httpMethod = "HEAD"
            _ = try? await client.data(for: head)
        }
    }

    private func withEdgeProxy(
        url: URL,
        failure: @escaping @Sendable (HLSSourceError) -> Void = { _ in },
        operation: (HLSProxySession) async throws -> Void
    ) async throws {
        let context = try sourceContext(url: url)
        let transport = SourceTestTransport(responses: [context.entryURL: .init(responseURL: context.entryURL,
            data: Data([0x47, 0x00]), completeness: .prefix)])
        let resolver = URLSessionPlaybackSourceResolver(transport: transport)
        let source = try await resolver.resolve(context, reason: .initial)
        let owner = try XCTUnwrap(context.owner)
        let proxy = try await HLSByteProxy.start(source: source,
            lifecycle: .init(backendIdentity: owner.backendIdentity, outputNonce: owner.outputLifecycleNonce),
            resolver: resolver, failure: failure)
        var testError: (any Error)?
        do { try await operation(proxy) } catch { testError = error }
        await resolver.invalidate()
        let joined = await proxy.retire()
        XCTAssertTrue(joined)
        XCTAssertEqual(proxy.admissionUsage.bytes, 128 * 1_024)
        XCTAssertEqual(proxy.admissionUsage.transfers, 0)
        XCTAssertEqual(proxy.admissionUsage.connections, 0)
        XCTAssertEqual(proxy.observedIO.readWindows, 0)
        XCTAssertEqual(proxy.observedIO.pendingSendAliases, 0)
        if let testError { throw testError }
    }
}

private final class ProxyBackpressureFailureRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [HLSSourceError] = []
    var values: [HLSSourceError] { lock.withLock { stored } }
    func record(_ error: HLSSourceError) { lock.withLock { stored.append(error) } }
}

private final class ProxyEdgeOriginServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "org.vplayer.tests.proxy-edge-origin")
    private let responder: @Sendable (String, UInt16) -> Data
    private let lock = NSLock()
    private var port: UInt16 = 0
    private var startup: CheckedContinuation<Void, any Error>?

    private init(responder: @escaping @Sendable (String, UInt16) -> Data) throws {
        self.responder = responder
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(IPv4Address("127.0.0.1")!), port: .any)
        listener = try NWListener(using: params)
    }

    static func start(responder: @escaping @Sendable (String, UInt16) -> Data) async throws -> ProxyEdgeOriginServer {
        let server = try ProxyEdgeOriginServer(responder: responder)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            server.lock.withLock { server.startup = continuation }
            server.listener.newConnectionHandler = { [weak server] conn in server?.handle(conn) }
            server.listener.stateUpdateHandler = { [weak server] state in
                guard let server else { return }
                switch state {
                case .ready:
                    let pending = server.lock.withLock { () -> CheckedContinuation<Void, any Error>? in
                        guard let p = server.listener.port else { return nil }
                        server.port = p.rawValue
                        defer { server.startup = nil }
                        return server.startup
                    }
                    pending?.resume()
                case .failed(let err):
                    let pending = server.lock.withLock { () -> CheckedContinuation<Void, any Error>? in
                        defer { server.startup = nil }
                        return server.startup
                    }
                    pending?.resume(throwing: err)
                default: break
                }
            }
            server.listener.start(queue: server.queue)
        }
        return server
    }

    func url(_ path: String) -> URL {
        let p = lock.withLock { port }
        return URL(string: "http://127.0.0.1:\(p)\(path)")!
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1_024) { [weak self] data, _, _, _ in
            guard let self else { conn.cancel(); return }
            let text = String(decoding: data ?? Data(), as: UTF8.self)
            let firstLine = text.split(separator: "\r\n", maxSplits: 1).first ?? ""
            let parts = firstLine.split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : "/"
            let p = self.lock.withLock { self.port }
            let reply = self.responder(path, p)
            conn.send(content: reply, completion: .contentProcessed { _ in conn.cancel() })
        }
    }

    func close() async {
        listener.cancel()
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }
}

private final class SlowProxySocket: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "org.vplayer.tests.slow-proxy-reader")
    private let callbacks = DispatchGroup()
    private var connection: NWConnection?
    private var ready: CheckedContinuation<Void, any Error>?
    private var stopped: CheckedContinuation<Void, Never>?
    private var done = false
    func start(_ url: URL) async throws {
        guard let port = url.port, let endpoint = NWEndpoint.Port(rawValue: UInt16(port)) else { throw HLSSourceError.invalidURL }
        let connection = NWConnection(host: "127.0.0.1", port: endpoint, using: .tcp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in self?.state(state) }
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { ready = continuation }
            connection.start(queue: queue)
        }
        let request = Data("GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n".utf8)
        callbacks.enter()
        try await withCheckedThrowingContinuation { continuation in
            connection.send(content: request, completion: .contentProcessed { [callbacks] error in
                callbacks.leave()
                if error == nil { continuation.resume() } else { continuation.resume(throwing: HLSSourceError.network) }
            })
        }
    }
    func readToEnd(maximumBytes: Int) async throws -> Data {
        guard let connection, maximumBytes > 0 else { throw HLSSourceError.network }
        var bytes = Data()
        while true {
            callbacks.enter()
            let next: (Data, Bool) = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1_024) { [callbacks] data, _, complete, error in
                    defer { callbacks.leave() }
                    if error != nil { continuation.resume(throwing: HLSSourceError.network) }
                    else { continuation.resume(returning: (data ?? Data(), complete)) }
                }
            }
            guard next.0.count <= maximumBytes - bytes.count else { throw HLSSourceError.byteLimit }
            bytes.append(next.0)
            if next.1 { return bytes }
        }
    }
    private func state(_ state: NWConnection.State) {
        switch state {
        case .ready:
            let pending = lock.withLock { defer { ready = nil }; return ready }; pending?.resume()
        case .failed: connection?.cancel()
        case .cancelled:
            let values = lock.withLock { done = true; defer { ready = nil; stopped = nil }; return (ready, stopped) }
            values.0?.resume(throwing: HLSSourceError.network); values.1?.resume()
        default: break
        }
    }
    func close() async {
        guard let connection else { return }
        connection.cancel()
        await withCheckedContinuation { continuation in
            let finished = lock.withLock { () -> Bool in if done { return true }; stopped = continuation; return false }
            if finished { continuation.resume() }
        }
        await withCheckedContinuation { continuation in callbacks.notify(queue: queue) { continuation.resume() } }
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
        connection.stateUpdateHandler = nil
    }
}

private struct ProxyTransferMeasurement {
    let cpu: Double
    let footprint: UInt64
    static func sample() throws -> Self {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw HLSSourceError.network }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { throw HLSSourceError.network }
        return .init(cpu: Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) +
            Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000, footprint: info.phys_footprint)
    }
}

private final class ProxyFirstByteObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt8?
    var first: UInt8? { lock.withLock { value } }
    func record(_ value: UInt8) { lock.withLock { if self.value == nil { self.value = value } } }
}

/// Bounded raw-wire oracle for the proxy's ordinary synthetic HTTP response.
/// URLSession is deliberately not involved in parsing or transfer decoding.
private struct ProxyRawChunkedResponse {
    let status: Int
    let headers: [String: String]
    let payload: Data
    let chunks: Int
    init(_ wire: Data, maximumPayloadBytes: Int) throws {
        let separator = Data("\r\n\r\n".utf8)
        let lineEnd = Data("\r\n".utf8)
        guard let boundary = wire.range(of: separator), boundary.lowerBound <= 16 * 1_024,
              let text = String(data: wire[..<boundary.lowerBound], encoding: .utf8) else { throw HLSSourceError.network }
        let lines = text.components(separatedBy: "\r\n")
        let statusFields = lines.first?.split(separator: " ") ?? []
        guard statusFields.count >= 2, statusFields[0] == "HTTP/1.1", statusFields[1].utf8.count == 3,
              statusFields[1].utf8.allSatisfy({ (48...57).contains($0) }),
              let status = Int(statusFields[1]) else { throw HLSSourceError.network }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw HLSSourceError.network }
            let name = String(line[..<colon]).lowercased()
            guard !name.isEmpty, headers[name] == nil else { throw HLSSourceError.network }
            headers[name] = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        }
        guard headers["transfer-encoding"]?.lowercased() == "chunked", headers["content-length"] == nil else { throw HLSSourceError.network }
        var cursor = boundary.upperBound
        var payload = Data(capacity: maximumPayloadBytes)
        var chunks = 0
        while true {
            guard let end = wire.range(of: lineEnd, in: cursor..<wire.endIndex),
                  end.lowerBound - cursor <= 16,
                  let token = String(data: wire[cursor..<end.lowerBound], encoding: .utf8), !token.isEmpty,
                  token.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                  let length = Int(token, radix: 16) else { throw HLSSourceError.network }
            cursor = end.upperBound
            if length == 0 {
                guard wire[cursor...] == lineEnd else { throw HLSSourceError.network }
                break
            }
            guard length <= maximumPayloadBytes - payload.count,
                  length <= wire.endIndex - cursor, wire.endIndex - cursor - length >= 2,
                  wire[(cursor + length)..<(cursor + length + 2)] == lineEnd else { throw HLSSourceError.network }
            payload.append(wire[cursor..<(cursor + length)])
            cursor += length + 2; chunks += 1
        }
        self.status = status; self.headers = headers; self.payload = payload; self.chunks = chunks
    }
}
