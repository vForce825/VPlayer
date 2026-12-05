// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation
import Network
import XCTest
@testable import VPlayerCore

final class NetworkFailureMapperTests: XCTestCase {
    func testRedactedURLRemovesCredentialsQueryAndFragmentWhilePreservingPort() {
        XCTAssertEqual(
            RedactedURL.string(
                URL(string: "https://user:pass@example.test:8443/list?token=secret#x")!
            ),
            "https://example.test:8443/list"
        )
        XCTAssertEqual(
            RedactedURL.string(URL(string: "https://user@example.test/list")!),
            "https://example.test/list"
        )
        XCTAssertEqual(
            RedactedURL.string(URL(string: "https://example.test/list.m3u")!),
            "https://example.test/list.m3u"
        )
    }

    func testNetworkFailureSplitUserMessageHandlesDiagnosticSeparatorAndEdgeCases() {
        let diagnostic = ErrorDiagnosticSnapshot(typeName: "URLError", code: "-1001", message: "timeout")
        let failure = NetworkFailure(code: "network.timeout", message: "连接服务器超时。", diagnostic: diagnostic)
        XCTAssertEqual(failure.userMessage, failure.message)

        let split = NetworkFailure.splitUserMessage(failure.userMessage)
        XCTAssertEqual(split.headline, "连接服务器超时。")
        XCTAssertEqual(split.diagnostic, diagnostic.summary)

        let plain = NetworkFailure(code: "network.offline", message: "设备当前未连接到网络。")
        let plainSplit = NetworkFailure.splitUserMessage(plain.userMessage)
        XCTAssertEqual(plainSplit.headline, "设备当前未连接到网络。")
        XCTAssertNil(plainSplit.diagnostic)

        let trailingEmpty = NetworkFailure.splitUserMessage("  主说明  \(NetworkFailure.diagnosticSeparator)   \n ")
        XCTAssertEqual(trailingEmpty.headline, "主说明")
        XCTAssertNil(trailingEmpty.diagnostic)

        let emptyHeadlineRaw = "  \(NetworkFailure.diagnosticSeparator)  详细错误  "
        let emptyHeadlineSplit = NetworkFailure.splitUserMessage(emptyHeadlineRaw)
        XCTAssertEqual(emptyHeadlineSplit.headline, emptyHeadlineRaw)
        XCTAssertEqual(emptyHeadlineSplit.diagnostic, "详细错误")
    }

    func testEPERMMappingsAreRestrictedToLocalHosts() {
        let permissionError = NSError(
            domain: NSURLErrorDomain,
            code: URLError.cannotConnectToHost.rawValue,
            userInfo: [
                NSUnderlyingErrorKey: NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(EPERM)
                )
            ]
        )

        let local = NetworkFailureMapper.map(
            permissionError,
            for: URL(string: "http://iptv.router/list.m3u")!
        )
        let publicHost = NetworkFailureMapper.map(
            permissionError,
            url: URL(string: "https://example.com/list.m3u")!
        )

        XCTAssertEqual(local.code, "network.localPermissionDenied")
        XCTAssertTrue(local.message.contains("请在“设置”中允许 VPlayer 访问本地网络后重试。"))
        XCTAssertTrue(local.message.contains("NSPOSIXErrorDomain(1)"))
        XCTAssertTrue(local.message.contains("NSURLErrorDomain(-1004)"))
        XCTAssertEqual(publicHost.code, "network.connectionFailed")
        XCTAssertTrue(publicHost.message.contains("NSPOSIXErrorDomain(1)"))
        XCTAssertFalse(publicHost.message.contains("允许 VPlayer 访问本地网络"))
        XCTAssertNotEqual(publicHost.message, local.message)
    }

    func testNetworkFailuresDistinguishURLErrorCausesAndPreserveSystemCodes() {
        let cases: [(URLError.Code, String)] = [
            (.timedOut, "network.timeout"),
            (.cannotFindHost, "network.dns"),
            (.dnsLookupFailed, "network.dns"),
            (.cannotConnectToHost, "network.connectionFailed"),
            (.networkConnectionLost, "network.connectionFailed"),
            (.notConnectedToInternet, "network.offline"),
            (.dataNotAllowed, "network.offline"),
            (.secureConnectionFailed, "network.tls"),
            (.serverCertificateHasBadDate, "network.tls"),
            (.serverCertificateUntrusted, "network.tls"),
            (.serverCertificateHasUnknownRoot, "network.tls"),
            (.serverCertificateNotYetValid, "network.tls"),
            (.clientCertificateRejected, "network.tls"),
            (.clientCertificateRequired, "network.tls"),
            (.cancelled, "network.cancelled"),
            (.badURL, "network.url.invalid"),
            (.unsupportedURL, "network.url.unsupported"),
            (.userAuthenticationRequired, "network.authentication"),
            (.userCancelledAuthentication, "network.authentication.cancelled"),
            (.badServerResponse, "network.response.invalid"),
            (.cannotDecodeRawData, "network.response.decode"),
            (.cannotDecodeContentData, "network.response.decode"),
            (.cannotParseResponse, "network.response.parse"),
        ]
        for (code, expected) in cases {
            let failure = NetworkFailureMapper.map(
                URLError(code), for: URL(string: "https://example.test/live")!
            )
            XCTAssertEqual(failure.code, expected, "系统错误码 \(code.rawValue)")
            XCTAssertTrue(failure.message.contains(NSURLErrorDomain))
            XCTAssertTrue(failure.message.contains(String(code.rawValue)))
            XCTAssertTrue(NetworkFailureMapper.isNetworkError(URLError(code)))
        }
    }

    func testCancellationAndNWErrorTLSDNSAndPOSIXCasesMapAccurately() {
        let publicURL = URL(string: "https://example.test/live")!
        XCTAssertEqual(
            NetworkFailureMapper.map(CancellationError(), for: publicURL).code,
            "network.cancelled"
        )

        let tlsFailure = NetworkFailureMapper.map(NWError.tls(-9_800), for: publicURL)
        XCTAssertEqual(tlsFailure.code, "network.tls")
        XCTAssertTrue(tlsFailure.message.contains("安全连接握手失败"))

        let dnsFailure = NetworkFailureMapper.map(NWError.dns(-65_554), for: publicURL)
        XCTAssertEqual(dnsFailure.code, "network.dns")
        XCTAssertTrue(NetworkFailureMapper.isNetworkError(NWError.tls(-9_800)))

        let posixCases: [(POSIXErrorCode, String)] = [
            (.ETIMEDOUT, "network.timeout"),
            (.ENETDOWN, "network.offline"),
            (.ENETUNREACH, "network.offline"),
            (.EHOSTUNREACH, "network.connectionFailed"),
            (.ECONNREFUSED, "network.connectionFailed"),
            (.ECONNRESET, "network.connectionFailed"),
            (.ECONNABORTED, "network.connectionFailed"),
            (.EACCES, "network.connectionFailed"),
        ]
        for (code, expected) in posixCases {
            let nwFailure = NetworkFailureMapper.map(NWError.posix(code), for: publicURL)
            XCTAssertEqual(nwFailure.code, expected, "NWError.posix(\(code.rawValue))")
            XCTAssertTrue(nwFailure.message.contains(String(code.rawValue)))

            let nsPosix = NSError(domain: NSPOSIXErrorDomain, code: Int(code.rawValue))
            XCTAssertEqual(NetworkFailureMapper.map(nsPosix, for: publicURL).code, expected)
            XCTAssertTrue(NetworkFailureMapper.isNetworkError(nsPosix))
        }
    }

    func testUnknownNetworkFailurePreservesTypeAndReasonWithoutAddressesOrCredentials() {
        let failure = NetworkFailureMapper.map(
            DiagnosticDownloadError(
                errorDescription: "解码资源失败，原因标记 codec-42；https://user:pass@example.test/live?token=secret；/Users/private/cache.bin"
            ),
            for: URL(string: "https://example.test/live")!
        )
        XCTAssertEqual(failure.code, "network.unknown")
        XCTAssertTrue(failure.message.contains("DiagnosticDownloadError"))
        XCTAssertTrue(failure.message.contains("codec-42"))
        XCTAssertFalse(failure.message.contains("example.test"))
        XCTAssertFalse(failure.message.contains("secret"))
        XCTAssertFalse(failure.message.contains("/Users/private"))
    }

    func testDiagnosticSnapshotRedactsIPv4IPv6CredentialsPathsAndControlCharacters() {
        let ipAndSecretSnapshot = ErrorDiagnosticSnapshot(
            typeName: "TestError\r\n\u{0000}\tName",
            message: "connect 192.168.1.42:8080 and [fe80::1%en0] password=hunter2 authorization:BearerXYZ api_key:abc123 \u{001B}\u{007F}ok"
        )
        let summary = ipAndSecretSnapshot.summary
        XCTAssertFalse(summary.contains("192.168.1.42"), summary)
        XCTAssertFalse(summary.contains("8080"), summary)
        XCTAssertFalse(summary.contains("fe80::1"), summary)
        XCTAssertFalse(summary.contains("hunter2"), summary)
        XCTAssertFalse(summary.contains("BearerXYZ"), summary)
        XCTAssertFalse(summary.contains("abc123"), summary)
        XCTAssertFalse(summary.contains("\r"), summary)
        XCTAssertFalse(summary.contains("\n"), summary)
        XCTAssertFalse(summary.contains("\t"), summary)
        XCTAssertFalse(summary.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }, summary)
        XCTAssertTrue(summary.contains("（地址已隐藏）"), summary)
        XCTAssertTrue(summary.contains("（凭据已隐藏）"), summary)
        XCTAssertTrue(summary.contains("ok"), summary)

        let pathAndAltSecrets = ErrorDiagnosticSnapshot(
            typeName: "PathError",
            message: "~/Library/Caches/vplayer.db access_token=tok999 passwd=pw1 secret=sec1"
        )
        XCTAssertFalse(pathAndAltSecrets.summary.contains("Library"), pathAndAltSecrets.summary)
        XCTAssertFalse(pathAndAltSecrets.summary.contains("tok999"), pathAndAltSecrets.summary)
        XCTAssertFalse(pathAndAltSecrets.summary.contains("pw1"), pathAndAltSecrets.summary)
        XCTAssertFalse(pathAndAltSecrets.summary.contains("sec1"), pathAndAltSecrets.summary)
        XCTAssertTrue(pathAndAltSecrets.summary.contains("（路径已隐藏）"), pathAndAltSecrets.summary)
        XCTAssertTrue(pathAndAltSecrets.summary.contains("（凭据已隐藏）"), pathAndAltSecrets.summary)
    }

    func testDiagnosticSnapshotTerminatesOnCyclicNSErrorChainAndTruncatesBeyondFourLevels() {
        let nodeA = CyclicNSError(domain: "CycleA", code: 1, label: "node-a")
        let nodeB = CyclicNSError(domain: "CycleB", code: 2, label: "node-b")
        nodeA.nextError = nodeB
        nodeB.nextError = nodeA
        defer {
            nodeA.nextError = nil
            nodeB.nextError = nil
        }

        let cyclicSnapshot = ErrorDiagnosticSnapshot(nodeA)
        XCTAssertTrue(cyclicSnapshot.summary.contains("CycleA(1)"), cyclicSnapshot.summary)
        XCTAssertTrue(cyclicSnapshot.summary.contains("CycleB(2)"), cyclicSnapshot.summary)
        // Mapping against a local host exercises containsPermissionDenial cycle protection too.
        let cyclicMapped = NetworkFailureMapper.map(nodeA, for: URL(string: "http://192.168.1.1/live")!)
        XCTAssertEqual(cyclicMapped.code, "network.unknown")

        // Build a 6-level error chain; only the outer error plus 3 underlying levels (depths 0..3) are traversed.
        let level5 = NSError(domain: "L5", code: 5, userInfo: [NSLocalizedDescriptionKey: "m5"])
        let level4 = NSError(domain: "L4", code: 4, userInfo: [
            NSLocalizedDescriptionKey: "m4",
            NSUnderlyingErrorKey: level5,
        ])
        let level3 = NSError(domain: "L3", code: 3, userInfo: [
            NSLocalizedDescriptionKey: "m3",
            NSUnderlyingErrorKey: level4,
        ])
        let level2 = NSError(domain: "L2", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "m2",
            NSUnderlyingErrorKey: level3,
        ])
        let level1 = NSError(domain: "L1", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "m1",
            NSUnderlyingErrorKey: level2,
        ])
        let level0 = NSError(domain: "L0", code: 0, userInfo: [
            NSLocalizedDescriptionKey: "m0",
            NSUnderlyingErrorKey: level1,
        ])

        let deepSnapshot = ErrorDiagnosticSnapshot(level0)
        XCTAssertTrue(deepSnapshot.summary.contains("L0(0)"), deepSnapshot.summary)
        XCTAssertTrue(deepSnapshot.summary.contains("L1(1)"), deepSnapshot.summary)
        XCTAssertTrue(deepSnapshot.summary.contains("L2(2)"), deepSnapshot.summary)
        XCTAssertTrue(deepSnapshot.summary.contains("L3(3)"), deepSnapshot.summary)
        XCTAssertFalse(deepSnapshot.summary.contains("L4(4)"), deepSnapshot.summary)
        XCTAssertFalse(deepSnapshot.summary.contains("L5(5)"), deepSnapshot.summary)
    }

    func testDiagnosticSnapshotHandlesPlainNSErrorAndMultipleUnderlyingErrors() {
        let bare = NSError(domain: "BareDomain", code: 7)
        let bareSnapshot = ErrorDiagnosticSnapshot(bare)
        XCTAssertTrue(bareSnapshot.summary.contains("BareDomain(7)"))
        XCTAssertTrue(bareSnapshot.summary.contains("系统未提供原始错误说明"))

        let multi = NSError(domain: "OuterMulti", code: 10, userInfo: [
            NSLocalizedDescriptionKey: "outer",
            NSMultipleUnderlyingErrorsKey: [
                NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [
                    NSLocalizedDescriptionKey: "denied"
                ])
            ]
        ])
        let mapped = NetworkFailureMapper.map(multi, for: URL(string: "http://box.local./list.m3u")!)
        XCTAssertEqual(mapped.code, "network.localPermissionDenied")
        XCTAssertTrue(mapped.message.contains("NSPOSIXErrorDomain(\(EACCES))"))
    }

    func testDiagnosticSnapshotBoundsUnicodeTextAndPreservesTheErrorCode() {
        let snapshot = ErrorDiagnosticSnapshot(
            typeName: String(repeating: "错误类型", count: 100),
            code: "diagnostic.code.42",
            message: String(repeating: "中文原始说明", count: 200)
        )
        XCTAssertLessThanOrEqual(snapshot.typeName.utf8.count, 128)
        XCTAssertLessThanOrEqual(snapshot.summary.utf8.count, 128 + 3 + 256)
        XCTAssertTrue(snapshot.summary.contains("diagnostic.code.42"))
        XCTAssertFalse(snapshot.summary.contains("\u{FFFD}"))
        XCTAssertEqual(String(describing: snapshot), snapshot.summary)
        XCTAssertEqual(ErrorDiagnosticSnapshot(snapshot), snapshot)
    }

    func testDiagnosticSnapshotDoesNotRetainTheOriginalError() {
        weak var original: NSError?
        let snapshot = autoreleasepool {
            let error = NSError(domain: "OriginalDomain", code: 42, userInfo: [
                NSLocalizedDescriptionKey: "原始说明 codec-42"
            ])
            original = error
            return ErrorDiagnosticSnapshot(error)
        }
        XCTAssertNil(original)
        XCTAssertTrue(snapshot.summary.contains("OriginalDomain(42)"))
        XCTAssertTrue(snapshot.summary.contains("codec-42"))
    }

    func testWrappedNetworkFailureIncludesUnderlyingCause() {
        let error = NSError(domain: "OuterDomain", code: 42, userInfo: [
            NSLocalizedDescriptionKey: "下载请求失败",
            NSUnderlyingErrorKey: NSError(domain: NSURLErrorDomain, code: URLError.timedOut.rawValue, userInfo: [
                NSLocalizedDescriptionKey: "原始超时说明"
            ])
        ])
        let failure = NetworkFailureMapper.map(error, for: URL(string: "https://example.test/live")!)
        XCTAssertEqual(failure.code, "network.timeout")
        XCTAssertTrue(failure.message.contains("OuterDomain(42)"))
        XCTAssertTrue(failure.message.contains("NSURLErrorDomain(-1001)"))
        XCTAssertTrue(failure.message.contains("原始超时说明"))
    }

    func testWrappedStorageFailureIsNotClassifiedAsNetworkFailure() {
        let error = NSError(domain: "StoreDomain", code: 42, userInfo: [
            NSUnderlyingErrorKey: CocoaError(.fileWriteOutOfSpace)
        ])
        XCTAssertFalse(NetworkFailureMapper.isNetworkError(error))
    }

    func testDNSPolicyDenialMapsOnlyForLocalHosts() {
        let policyDenied = NWError.dns(-65_570)

        XCTAssertEqual(
            NetworkFailureMapper.map(
                policyDenied,
                for: URL(string: "http://receiver.local/list.m3u")!
            ).code,
            "network.localPermissionDenied"
        )
        XCTAssertEqual(
            NetworkFailureMapper.map(
                policyDenied,
                for: URL(string: "https://example.com/list.m3u")!
            ).code,
            "network.dns"
        )
    }

    func testLocalHostClassifierCoversPrivateLoopbackAndLocalSuffixesConservatively() {
        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        let localURLs = [
            "http://router/list",
            "http://box.local/list",
            "http://box.local./list",
            "http://box.lan/list",
            "http://box.home/list",
            "http://box.home.arpa/list",
            "http://127.0.0.1/list",
            "http://10.0.0.1/list",
            "http://172.31.0.1/list",
            "http://192.168.1.1/list",
            "http://169.254.1.1/list",
            "http://[::1]/list",
            "http://[fe80::1]/list",
            "http://[fe80::1%25en0]/list",
        ]

        for value in localURLs {
            XCTAssertEqual(
                NetworkFailureMapper.map(error, for: URL(string: value)!).code,
                "network.localPermissionDenied",
                value
            )
        }
        for value in [
            "https://example.com/list",
            "http://172.32.0.1/list",
            "http://8.8.8.8/list",
            "http://[2001:4860:4860::8888]/list",
            "file:///tmp/list.m3u",
        ] {
            XCTAssertEqual(
                NetworkFailureMapper.map(error, for: URL(string: value)!).code,
                "network.connectionFailed",
                value
            )
        }
    }
}

private struct DiagnosticDownloadError: LocalizedError, Sendable {
    let errorDescription: String?
}

private final class CyclicNSError: NSError, @unchecked Sendable {
    var nextError: NSError?
    private let label: String

    init(domain: String, code: Int, label: String) {
        self.label = label
        super.init(domain: domain, code: code, userInfo: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var userInfo: [String: Any] {
        var info: [String: Any] = [NSLocalizedDescriptionKey: label]
        if let nextError {
            info[NSUnderlyingErrorKey] = nextError
        }
        return info
    }
}
