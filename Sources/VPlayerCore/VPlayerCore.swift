// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation

public enum VPlayerCore {
    #if os(macOS)
    public static let deploymentTarget = "macOS 27.0"
    #elseif os(iOS)
    public static let deploymentTarget = "iOS 27.0"
    #else
    public static let deploymentTarget = "tvOS 27.0"
    #endif
}

/// Formats the application marketing version and build number from a bundle's
/// Info.plist without stale hardcoded version fallbacks.
public struct AppVersionPresentation: Equatable, Sendable {
    public let shortVersion: String?
    public let buildNumber: String?

    public init(infoDictionary: [String: Any]?) {
        self.shortVersion = Self.normalized(infoDictionary?["CFBundleShortVersionString"] as? String)
        self.buildNumber = Self.normalized(infoDictionary?["CFBundleVersion"] as? String)
    }

    public init(bundle: Bundle = .main) {
        self.init(infoDictionary: bundle.infoDictionary)
    }

    public var displayText: String {
        switch (shortVersion, buildNumber) {
        case let (version?, build?) where build != version:
            return "\(version) (\(build))"
        case let (version?, _):
            return version
        case let (nil, build?):
            return build
        case (nil, nil):
            return "未知"
        }
    }

    private static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
