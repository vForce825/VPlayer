// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
@testable import VPlayerPlayback

final class DeferredPermanentSurfaceAdmission: DecodedVideoSurfaceAdmitting, @unchecked Sendable {
    private final class Scope: DecodedVideoSurfaceAdmitting, @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private let permanentFailureSink: @Sendable () -> Void

        init(permanentFailureSink: @escaping @Sendable () -> Void) {
            self.permanentFailureSink = permanentFailureSink
        }

        func admitSurface(bytes _: Int) -> DecodedVideoFrameRetentionTail? {
            lock.withLock { cancelled ? nil : nil }
        }

        func cancelSurfaceAdmission() { lock.withLock { cancelled = true } }

        func makeSurfaceSessionScope(
            permanentFailureSink _: @escaping @Sendable () -> Void
        ) -> any DecodedVideoSurfaceAdmitting { self }

        func reportLatePermanentFailure() { permanentFailureSink() }
    }

    private let lock = NSLock()
    private var scopes: [Scope] = []

    func admitSurface(bytes _: Int) -> DecodedVideoFrameRetentionTail? { nil }
    func cancelSurfaceAdmission() {}

    func makeSurfaceSessionScope(
        permanentFailureSink: @escaping @Sendable () -> Void
    ) -> any DecodedVideoSurfaceAdmitting {
        let scope = Scope(permanentFailureSink: permanentFailureSink)
        lock.withLock { scopes.append(scope) }
        return scope
    }

    func reportLatePermanentFailure(scope: Int) {
        lock.withLock { scopes.indices.contains(scope) ? scopes[scope] : nil }?
            .reportLatePermanentFailure()
    }
}
