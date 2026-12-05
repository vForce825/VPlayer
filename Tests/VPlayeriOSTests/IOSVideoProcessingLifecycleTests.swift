// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import UIKit
import XCTest
@testable import VPlayer
@testable import VPlayerPlayback

@MainActor
final class IOSVideoProcessingLifecycleTests: XCTestCase {
    func testApplicationNotificationsSynchronouslyCloseAndRestoreActualGPUAdmission() throws {
        let notifications = NotificationCenter()
        let gate = GPUVideoProcessingGate()
        let lifecycle = IOSVideoProcessingLifecycle(notifications: notifications,
            initiallyForeground: true, setForeground: { gate.setForeground($0) })
        defer { withExtendedLifetime(lifecycle) {} }
        for _ in 0..<20 {
            XCTAssertNil(try gate.withGPUAdmission { $0.finish() })
            notifications.post(name: UIApplication.willResignActiveNotification, object: nil)
            XCTAssertNotNil(try gate.withGPUAdmission { _ in XCTFail("Inactivity must fence GPU before delivery returns") })
            notifications.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            XCTAssertNil(try gate.withGPUAdmission { $0.finish() }, "Foreground must immediately restore admission")
        }
    }

    func testForegroundNotificationCannotOverrideAnActivePiPLease() throws {
        let notifications = NotificationCenter()
        let gate = GPUVideoProcessingGate()
        let lifecycle = IOSVideoProcessingLifecycle(notifications: notifications,
            initiallyForeground: false, setForeground: { gate.setForeground($0) })
        defer { withExtendedLifetime(lifecycle) {} }
        gate.setPictureInPicture(true)
        notifications.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertNotNil(try gate.withGPUAdmission { _ in XCTFail("Still in PiP") })
        gate.setPictureInPicture(false)
        XCTAssertNil(try gate.withGPUAdmission { $0.finish() })
    }
}
