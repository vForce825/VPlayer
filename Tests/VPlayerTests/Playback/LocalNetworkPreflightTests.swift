// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import Network
import XCTest
@testable import VPlayerCore
@testable import VPlayerPlayback

final class LocalNetworkPreflightTests: XCTestCase {
    func testLANURLClassifierIdentifiesPrivateAndLocalHostsWhileExcludingLoopbackAndPublicHosts() {
        let lanURLs = [
            "http://192.168.1.50:8080/live.ts",
            "https://10.0.0.12/stream.m3u8",
            "http://172.16.0.1/live",
            "http://172.31.255.254:8000/live",
            "http://169.254.10.20/live",
            "http://[fe80::1]:8080/live",
            "http://[fe80::1%25en0]/live",
            "http://[fd00::1234]/live",
            "http://[fc00::1]/live",
            "http://box.local/live.ts",
            "http://box.local./live.ts",
            "http://nas.lan/live.ts",
            "http://iptv.router/live.ts",
            "http://media.home/live.ts",
            "http://server.home.arpa/live.ts",
            "http://router/live.ts",
        ]
        for raw in lanURLs {
            let url = URL(string: raw)!
            XCTAssertTrue(
                NetworkFailureMapper.requiresLocalNetworkPermission(for: url),
                "预期局域网地址需要本地网络预检：\(raw)"
            )
        }

        let exemptURLs = [
            "http://127.0.0.1:18765/live.ts",
            "http://localhost:8080/live.ts",
            "http://LOCALHOST./live.ts",
            "http://[::1]:8080/live.ts",
            "https://example.com/live.m3u8",
            "http://8.8.8.8/live.ts",
            "http://172.32.0.1/live.ts",
            "http://[2001:4860:4860::8888]/live.ts",
            "rtmp://192.168.1.50/live",
            "file:///tmp/192.168.1.50.ts",
        ]
        for raw in exemptURLs {
            let url = URL(string: raw)!
            XCTAssertFalse(
                NetworkFailureMapper.requiresLocalNetworkPermission(for: url),
                "预期回环、公网或非 HTTP(S) 地址不触发本地网络预检：\(raw)"
            )
        }
    }

    func testStateEvaluationDetectsLocalPermissionDenialWithoutFalsePositives() {
        XCTAssertEqual(
            SystemLocalNetworkPreflight.evaluate(state: .ready, unsatisfiedReason: nil),
            .ready
        )
        XCTAssertEqual(
            SystemLocalNetworkPreflight.evaluate(
                state: .waiting(.posix(.EPERM)),
                unsatisfiedReason: .localNetworkDenied
            ),
            .denied(.posix(.EPERM))
        )
        XCTAssertEqual(
            SystemLocalNetworkPreflight.evaluate(
                state: .preparing,
                unsatisfiedReason: .localNetworkDenied
            ),
            .denied(nil)
        )
        XCTAssertEqual(
            SystemLocalNetworkPreflight.evaluate(
                state: .waiting(.dns(-65_570)),
                unsatisfiedReason: nil
            ),
            .denied(.dns(-65_570))
        )
        XCTAssertEqual(
            SystemLocalNetworkPreflight.evaluate(
                state: .waiting(.posix(.EPERM)),
                unsatisfiedReason: nil
            ),
            .awaitPermissionPrompt(.posix(.EPERM))
        )
        XCTAssertEqual(
            SystemLocalNetworkPreflight.evaluate(
                state: .waiting(.posix(.ECONNREFUSED)),
                unsatisfiedReason: nil
            ),
            .allowHandoff
        )
        XCTAssertEqual(
            SystemLocalNetworkPreflight.evaluate(
                state: .failed(.posix(.EPERM)),
                unsatisfiedReason: nil
            ),
            .denied(.posix(.EPERM))
        )
        XCTAssertEqual(
            SystemLocalNetworkPreflight.evaluate(
                state: .failed(.posix(.ECONNREFUSED)),
                unsatisfiedReason: nil
            ),
            .allowHandoff
        )
    }

    func testTCPProbeSucceedsAgainstLiveListenerAndCancelsCleanly() async throws {
        let listener = try NWListener(using: .tcp)
        let portQueue = DispatchQueue(label: "test.local-preflight.listener")
        let readyPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            final class Box: @unchecked Sendable {
                let lock = NSLock()
                var resumed = false
            }
            let box = Box()
            listener.newConnectionHandler = { connection in
                connection.start(queue: portQueue)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let port = listener.port?.rawValue
                    let shouldResume = box.lock.withLock {
                        guard !box.resumed else { return false }
                        box.resumed = true
                        return true
                    }
                    if shouldResume {
                        if let port {
                            continuation.resume(returning: port)
                        } else {
                            continuation.resume(throwing: URLError(.cannotFindHost))
                        }
                    }
                case .failed(let error):
                    let shouldResume = box.lock.withLock {
                        guard !box.resumed else { return false }
                        box.resumed = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.start(queue: portQueue)
        }
        defer { listener.cancel() }

        let preflight = SystemLocalNetworkPreflight(promptTimeout: .seconds(2), reachabilityTimeout: .seconds(2))
        try await preflight.probeTCP(host: "127.0.0.1", port: readyPort)
    }

    func testSampleBufferBackendPreflightsLANURLBeforeCreatingPipelineOrCallingFFmpeg() async throws {
        let lanURL = URL(string: "http://192.168.10.25:8080/live.ts")!
        let recorder = PreflightOrderRecorder()
        let pipelineFactory = OrderRecordingPipelineFactory(recorder: recorder)
        let preflight = RecordingLocalNetworkPreflight { url in
            recorder.record("preflight:\(url.absoluteString)")
        }
        let backend = SampleBufferPlaybackBackend(
            identity: makeBackendIdentity(),
            factory: pipelineFactory,
            localNetworkPreflight: preflight,
            tuning: .default,
            channelID: "lan-channel",
            url: lanURL
        )
        try await backend.preparePipeline()
        backend.startPipeline(readinessCycle: 1, initiallyPaused: false)

        XCTAssertEqual(recorder.events, [
            "preflight:http://192.168.10.25:8080/live.ts",
            "makePipeline:lan-channel",
            "pipelineStart:http://192.168.10.25:8080/live.ts",
        ])
    }

    func testSampleBufferBackendBlocksFFmpegAndSurfacesPermissionErrorWhenLANDenied() async throws {
        let lanURL = URL(string: "http://192.168.10.25:8080/live.ts")!
        let recorder = PreflightOrderRecorder()
        let pipelineFactory = OrderRecordingPipelineFactory(recorder: recorder)
        let preflight = RecordingLocalNetworkPreflight { _ in
            recorder.record("preflight-denied")
            throw PlaybackCoreError.localNetworkPermissionDenied(
                ErrorDiagnosticSnapshot(NWError.posix(.EPERM))
            )
        }
        let backendFactory = SystemPlaybackBackendFactory(
            pipelineFactory: pipelineFactory,
            localNetworkPreflight: preflight
        )

        #if os(macOS)
        let controller = await MainActor.run {
            Self.makeMacRoutedController(backendFactory: backendFactory)
        }
        let request = PlaybackRequest(
            sourceProfileID: UUID(),
            channelID: "lan-denied",
            streamURL: lanURL,
            title: "局域网频道"
        )
        let statesTask = Task { () -> [PlaybackState] in
            let stream = await controller.events()
            var collected: [PlaybackState] = []
            for await state in stream {
                collected.append(state)
                if case .failed = state { break }
            }
            return collected
        }
        await controller.play(request)
        let states = await statesTask.value
        let failed = states.compactMap { state -> PlaybackFailure? in
            if case let .failed(failure) = state { return failure }
            return nil
        }.first
        let failure = try XCTUnwrap(failed)
        XCTAssertEqual(failure.code, "network.localPermissionDenied")
        XCTAssertEqual(failure.retryDisposition, .retrySameRequest)
        XCTAssertTrue(failure.headlineMessage.contains("本地网络"), failure.headlineMessage)
        XCTAssertEqual(recorder.events, ["preflight-denied"])
        XCTAssertEqual(pipelineFactory.makeCount, 0, "本地网络权限被拒时绝不能继续创建管线或交给 FFmpeg")
        await controller.stop()
        #else
        let backend = try await backendFactory.makeBackend(
            kind: .sampleBuffer,
            identity: makeBackendIdentity(),
            tuning: .default,
            channelID: "lan-denied",
            url: lanURL
        ) { _ in } as! SampleBufferPlaybackBackend
        do {
            try await backend.preparePipeline()
            XCTFail("预期抛出本地网络权限错误")
        } catch let error as PlaybackCoreError {
            let failure = PlaybackController.failure(for: error)
            XCTAssertEqual(failure.code, "network.localPermissionDenied")
            XCTAssertEqual(failure.retryDisposition, .retrySameRequest)
        }
        XCTAssertEqual(pipelineFactory.makeCount, 0)
        #endif
    }

    func testPlaybackControllerCancelsPendingPreflightWithoutStartingFFmpeg() async throws {
        #if os(macOS)
        let lanURL = URL(string: "http://192.168.10.25:8080/live.ts")!
        let recorder = PreflightOrderRecorder()
        let pipelineFactory = OrderRecordingPipelineFactory(recorder: recorder)
        let entered = AsyncStream<Void>.makeStream()
        let preflight = RecordingLocalNetworkPreflight { _ in
            entered.continuation.yield()
            try await Task.sleep(for: .seconds(10))
        }
        let backendFactory = SystemPlaybackBackendFactory(
            pipelineFactory: pipelineFactory,
            localNetworkPreflight: preflight
        )
        let controller = await MainActor.run {
            Self.makeMacRoutedController(backendFactory: backendFactory)
        }
        let request = PlaybackRequest(
            sourceProfileID: UUID(),
            channelID: "lan-cancel",
            streamURL: lanURL,
            title: "取消预检"
        )
        let playTask = Task { await controller.play(request) }
        var iterator = entered.stream.makeAsyncIterator()
        _ = await iterator.next()
        await controller.stop(requestID: request.id)
        await playTask.value
        XCTAssertEqual(pipelineFactory.makeCount, 0)
        #endif
    }

    func testPlaybackControllerMapsLocalNetworkPermissionErrorAcrossCoreAndHLSBoundaries() {
        let coreFailure = PlaybackController.failure(
            for: .localNetworkPermissionDenied(
                ErrorDiagnosticSnapshot(NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)))
            )
        )
        XCTAssertEqual(coreFailure.code, "network.localPermissionDenied")
        XCTAssertEqual(coreFailure.retryDisposition, .retrySameRequest)
        XCTAssertTrue(coreFailure.headlineMessage.contains("本地网络"), coreFailure.headlineMessage)
        XCTAssertTrue(coreFailure.diagnosticDetail?.contains("NSPOSIXErrorDomain(1)") == true)

        let hlsFailure = PlaybackController.failure(
            for: .capture(HLSSourceError.localNetworkPermissionDenied, stage: "backend.prepare")
        )
        XCTAssertEqual(hlsFailure.code, "network.localPermissionDenied")
        XCTAssertEqual(hlsFailure.retryDisposition, .retrySameRequest)
        XCTAssertTrue(hlsFailure.headlineMessage.contains("本地网络"), hlsFailure.headlineMessage)

        let demuxEPERM = PlaybackController.resolvePipelineFailure(
            .ffmpegFailure(kind: .open, stage: .open, status: -Int32(EPERM)),
            url: URL(string: "http://192.168.1.50/live.ts")!
        )
        XCTAssertEqual(PlaybackController.failure(for: demuxEPERM).code, "network.localPermissionDenied")

        let publicEPERM = PlaybackController.resolvePipelineFailure(
            .ffmpegFailure(kind: .open, stage: .open, status: -Int32(EPERM)),
            url: URL(string: "https://example.com/live.ts")!
        )
        XCTAssertEqual(PlaybackController.failure(for: publicEPERM).code, "demux.open")
    }

    func testSystemLocalNetworkPreflightSkipsNonLANAndHandlesRefusedLoopbackAndCancellation() async throws {
        let preflight = SystemLocalNetworkPreflight(promptTimeout: .milliseconds(250), reachabilityTimeout: .milliseconds(250))
        try await preflight.preflight(url: URL(string: "https://example.invalid/live.m3u8")!)
        try await preflight.preflight(url: URL(string: "http://127.0.0.1:1/live.ts")!)

        // 关闭的回环端口会触发 ECONNREFUSED（非权限拒绝），probeTCP 应放行而不误判权限拒绝。
        let listener = try NWListener(using: .tcp)
        let portQueue = DispatchQueue(label: "test.local-preflight.closed-port")
        listener.newConnectionHandler = { connection in
            connection.cancel()
        }
        let unusedPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            final class Box: @unchecked Sendable {
                let lock = NSLock()
                var port: UInt16?
                var resumed = false
            }
            let box = Box()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let currentPort = listener.port?.rawValue
                    box.lock.withLock { box.port = currentPort }
                    listener.cancel()
                case .cancelled:
                    let result = box.lock.withLock { () -> UInt16? in
                        guard !box.resumed else { return nil }
                        box.resumed = true
                        return box.port
                    }
                    if let result {
                        continuation.resume(returning: result)
                    } else {
                        continuation.resume(throwing: URLError(.cannotFindHost))
                    }
                case .failed(let error):
                    let shouldResume = box.lock.withLock {
                        guard !box.resumed else { return false }
                        box.resumed = true
                        return true
                    }
                    if shouldResume { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.start(queue: portQueue)
        }
        try await preflight.probeTCP(host: "127.0.0.1", port: unusedPort)

        let cancelledTask = Task {
            try await preflight.probeTCP(host: "192.0.2.1", port: 80)
        }
        cancelledTask.cancel()
        do {
            try await cancelledTask.value
            XCTFail("取消的预检任务应抛出 CancellationError")
        } catch is CancellationError {}
    }

    private func makeBackendIdentity() -> PlaybackBackendIdentity {
        PlaybackBackendIdentity(
            sessionIdentity: PlaybackSessionIdentity(sessionID: 1, requestID: UUID()),
            backendGeneration: 1
        )
    }

    #if os(macOS)
    @MainActor
    private static func makeMacRoutedController(backendFactory: any PlaybackBackendFactory) -> PlaybackController {
        let registry = ControlTaskRegistry(allocator: PlaybackIdentityAllocator())
        let owner = try! PlaybackAudioSessionOwner(registry: registry, sdk: MacPlaybackAudioSessionSDK())
        let routeService = PlaybackAudioRouteService(registry: registry, owner: owner)
        return PlaybackController(
            registry: registry,
            audioSessionOwner: owner,
            routeService: routeService,
            audioEventMonitor: owner.monitor,
            backendFactory: backendFactory,
            allocator: registry.allocator
        )
    }
    #endif
}

private final class PreflightOrderRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    func record(_ event: String) { lock.withLock { recorded.append(event) } }
    var events: [String] { lock.withLock { recorded } }
}

private struct RecordingLocalNetworkPreflight: LocalNetworkPreflighting {
    let handler: @Sendable (URL) async throws -> Void
    func preflight(url: URL) async throws {
        try await handler(url)
    }
}

private final class OrderRecordingPipelineFactory: PlaybackPipelineFactory, @unchecked Sendable {
    private let lock = NSLock()
    private let recorder: PreflightOrderRecorder
    private var count = 0

    init(recorder: PreflightOrderRecorder) {
        self.recorder = recorder
    }

    var makeCount: Int { lock.withLock { count } }

    func makePipeline(
        tuning: PlaybackTuning,
        channelID: String,
        eventSink: @escaping @Sendable (PlaybackPipelineEvent) -> Void
    ) async throws -> any PlaybackPipelineProtocol {
        lock.withLock { count += 1 }
        recorder.record("makePipeline:\(channelID)")
        return StubPreparedPipeline(recorder: recorder)
    }
}

private final class StubPreparedPipeline: PlaybackPipelineProtocol, @unchecked Sendable {
    private let recorder: PreflightOrderRecorder
    init(recorder: PreflightOrderRecorder) { self.recorder = recorder }
    var presentationContext: PlaybackPresentationContext? { nil }
    var terminalMetricsProvider: (any PlaybackTerminalMetricsProviding)? { nil }
    func start(url: URL, readinessCycle: UInt64, initiallyPaused: Bool) {
        recorder.record("pipelineStart:\(url.absoluteString)")
    }
    func setPaused(_ paused: Bool, readinessCycle: UInt64) {}
    func setPlaybackRate(_ rate: Float) {}
    func setPlaybackRate(_ rate: Float, invocation: ControlTaskRegistry.BackendPositiveRateInvocation) {}
    func recoverFromAudioSessionReset(readinessCycle: UInt64) {}
    func setTuning(_ tuning: PlaybackTuning) {}
    func metricsSnapshot(window: Duration) -> PlaybackMetricsSnapshot? { nil }
    func stop() async {}
}
