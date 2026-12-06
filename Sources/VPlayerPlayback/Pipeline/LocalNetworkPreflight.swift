// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Darwin
import Foundation
import Network
import VPlayerCore

protocol LocalNetworkPreflighting: Sendable {
    func preflight(url: URL) async throws
}

/// 在把局域网 URL 交给底层 FFmpeg BSD Socket 之前，先通过 `NWConnection` 做一次轻量 TCP 预检：
/// 1. 在系统本地网络权限尚未决定时触发系统授权弹窗并等待用户响应；
/// 2. 在权限已被拒绝时立刻识别 `.localNetworkDenied` / `EPERM` / `-65570` 并阻断进入 FFmpeg。
struct SystemLocalNetworkPreflight: LocalNetworkPreflighting, Sendable {
    enum Evaluation: Equatable, Sendable {
        case pending
        case ready
        case awaitPermissionPrompt(NWError?)
        case allowHandoff
        case denied(NWError?)
    }

    private let promptTimeout: Duration
    private let reachabilityTimeout: Duration

    init(
        promptTimeout: Duration = .seconds(15),
        reachabilityTimeout: Duration = .seconds(4)
    ) {
        self.promptTimeout = promptTimeout
        self.reachabilityTimeout = reachabilityTimeout
    }

    func preflight(url: URL) async throws {
        try Task.checkCancellation()
        guard NetworkFailureMapper.requiresLocalNetworkPermission(for: url) else { return }
        guard let host = Self.normalizedEndpointHost(from: url),
              let scheme = url.scheme?.lowercased(),
              let port = UInt16(exactly: url.port ?? (scheme == "https" ? 443 : 80)) else {
            return
        }
        try await probeTCP(host: host, port: port)
    }

    func probeTCP(host: String, port: UInt16) async throws {
        try Task.checkCancellation()
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return }
        let attempt = ProbeAttempt(
            host: host,
            port: endpointPort,
            promptTimeout: promptTimeout,
            reachabilityTimeout: reachabilityTimeout
        )
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                attempt.start(continuation: continuation)
            }
        } onCancel: {
            attempt.cancel()
        }
    }

    static func evaluate(
        state: NWConnection.State,
        unsatisfiedReason: NWPath.UnsatisfiedReason?
    ) -> Evaluation {
        if case .ready = state {
            return .ready
        }
        if unsatisfiedReason == .localNetworkDenied {
            switch state {
            case .waiting(let error), .failed(let error):
                return .denied(error)
            default:
                return .denied(nil)
            }
        }
        switch state {
        case .waiting(let error):
            if isPolicyDenial(error) {
                return .denied(error)
            }
            if isPermissionWait(error) {
                return .awaitPermissionPrompt(error)
            }
            if isTransientReachabilityOrPeerRejection(error) {
                return .allowHandoff
            }
            return .pending
        case .failed(let error):
            if isPolicyDenial(error) || isPermissionWait(error) {
                return .denied(error)
            }
            return .allowHandoff
        case .setup, .preparing, .cancelled, .ready:
            return .pending
        @unknown default:
            return .pending
        }
    }

    private static func normalizedEndpointHost(from url: URL) -> String? {
        guard var host = url.host(percentEncoded: false) ?? url.host, !host.isEmpty else {
            return nil
        }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host.removeFirst()
            host.removeLast()
        }
        return host.isEmpty ? nil : host
    }

    private static func isPolicyDenial(_ error: NWError) -> Bool {
        if case let .dns(code) = error, Int(code) == -65_570 {
            return true
        }
        return false
    }

    private static func isPermissionWait(_ error: NWError) -> Bool {
        if case let .posix(code) = error {
            return code == .EPERM || code == .EACCES
        }
        return false
    }

    private static func isTransientReachabilityOrPeerRejection(_ error: NWError) -> Bool {
        guard case let .posix(code) = error else { return false }
        switch code {
        case .ECONNREFUSED, .ECONNRESET, .ECONNABORTED, .ENETDOWN, .ENETUNREACH:
            return true
        default:
            return false
        }
    }
}

private final class ProbeAttempt: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "org.vplayer.playback.local-network-preflight")
    private let connection: NWConnection
    private let promptTimeout: Duration
    private let reachabilityTimeout: Duration
    private var continuation: CheckedContinuation<Void, any Error>?
    private var reachabilityTimer: DispatchWorkItem?
    private var promptTimer: DispatchWorkItem?
    private var latestState: NWConnection.State = .setup
    private var latestPath: NWPath?
    private var permissionWaitError: NWError?
    private var cancelledBeforeStart = false
    private var finished = false

    init(
        host: String,
        port: NWEndpoint.Port,
        promptTimeout: Duration,
        reachabilityTimeout: Duration
    ) {
        self.connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        self.promptTimeout = promptTimeout
        self.reachabilityTimeout = reachabilityTimeout
    }

    func start(continuation: CheckedContinuation<Void, any Error>) {
        let immediateFailure: Result<Void, any Error>? = lock.withLock {
            guard !finished else { return .success(()) }
            if cancelledBeforeStart || Task.isCancelled {
                finished = true
                connection.cancel()
                return .failure(CancellationError())
            }
            self.continuation = continuation
            connection.pathUpdateHandler = { [weak self] path in
                self?.handlePathUpdate(path)
            }
            connection.stateUpdateHandler = { [weak self] state in
                self?.handleStateUpdate(state)
            }
            scheduleTimersLocked()
            return nil
        }
        if let immediateFailure {
            continuation.resume(with: immediateFailure)
            return
        }
        connection.start(queue: queue)
    }

    func cancel() {
        finish(with: .failure(CancellationError()), cancelledBeforeStartFlag: true)
    }

    private func handlePathUpdate(_ path: NWPath) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        latestPath = path
        let state = latestState
        lock.unlock()
        evaluateLockedEntry(state: state, path: path)
    }

    private func handleStateUpdate(_ state: NWConnection.State) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        latestState = state
        let path = latestPath ?? connection.currentPath
        lock.unlock()
        evaluateLockedEntry(state: state, path: path)
    }

    private func evaluateLockedEntry(state: NWConnection.State, path: NWPath?) {
        let evaluation = SystemLocalNetworkPreflight.evaluate(
            state: state,
            unsatisfiedReason: path?.unsatisfiedReason
        )
        switch evaluation {
        case .pending:
            break
        case .ready, .allowHandoff:
            finish(with: .success(()))
        case .awaitPermissionPrompt(let error):
            lock.withLock {
                if let error {
                    permissionWaitError = error
                }
            }
        case .denied(let error):
            let snapshot = error.map { ErrorDiagnosticSnapshot($0) }
                ?? ErrorDiagnosticSnapshot(NWError.posix(.EPERM))
            finish(with: .failure(PlaybackCoreError.localNetworkPermissionDenied(snapshot)))
        }
    }

    private func scheduleTimersLocked() {
        let reachabilityWork = DispatchWorkItem { [weak self] in
            self?.handleReachabilityTimeout()
        }
        reachabilityTimer = reachabilityWork
        queue.asyncAfter(deadline: .now() + dispatchInterval(reachabilityTimeout), execute: reachabilityWork)

        let promptWork = DispatchWorkItem { [weak self] in
            self?.handlePromptTimeout()
        }
        promptTimer = promptWork
        queue.asyncAfter(deadline: .now() + dispatchInterval(promptTimeout), execute: promptWork)
    }

    private func handleReachabilityTimeout() {
        let shouldHandoff = lock.withLock { () -> Bool in
            guard !finished else { return false }
            // 若当前处于系统本地网络弹窗等待态，则继续等待至 promptTimeout。
            return permissionWaitError == nil
        }
        if shouldHandoff {
            finish(with: .success(()))
        }
    }

    private func handlePromptTimeout() {
        let deniedError: NWError? = lock.withLock {
            guard !finished else { return nil }
            return permissionWaitError
        }
        if let deniedError {
            finish(with: .failure(PlaybackCoreError.localNetworkPermissionDenied(ErrorDiagnosticSnapshot(deniedError))))
        } else {
            finish(with: .success(()))
        }
    }

    private func finish(with result: Result<Void, any Error>, cancelledBeforeStartFlag: Bool = false) {
        let continuationToResume: CheckedContinuation<Void, any Error>? = lock.withLock {
            if cancelledBeforeStartFlag {
                cancelledBeforeStart = true
            }
            guard !finished else { return nil }
            finished = true
            reachabilityTimer?.cancel()
            reachabilityTimer = nil
            promptTimer?.cancel()
            promptTimer = nil
            connection.stateUpdateHandler = nil
            connection.pathUpdateHandler = nil
            connection.cancel()
            let cont = continuation
            continuation = nil
            return cont
        }
        continuationToResume?.resume(with: result)
    }

    private func dispatchInterval(_ duration: Duration) -> DispatchTimeInterval {
        let components = duration.components
        let millis = Int64(components.seconds) * 1_000 + components.attoseconds / 1_000_000_000_000_000
        return .milliseconds(Int(max(1, min(millis, Int64(Int.max)))))
    }
}
