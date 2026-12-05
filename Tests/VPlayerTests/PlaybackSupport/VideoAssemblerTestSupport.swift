// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import CoreMedia
import Foundation
import XCTest
@testable import VPlayerPlayback

protocol VideoAssemblerTestSupport {}

extension VideoAssemblerTestSupport where Self: XCTestCase {
    func notSyncAttachment(_ sampleBuffer: CMSampleBuffer) throws -> Bool {
        guard let rawAttachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) else {
            return false
        }
        let attachments = rawAttachments as NSArray
        let first = try XCTUnwrap(attachments.firstObject as? NSDictionary)
        return (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
    }
}

extension VideoAssemblerEvent {
    var accessUnit: CompressedVideoAccessUnit? {
        guard case let .accessUnit(value) = self else { return nil }
        return value
    }

    var formatFingerprint: MediaFormatFingerprint? {
        guard case let .format(_, value) = self else { return nil }
        return value
    }
}

final class ParserPushResult: @unchecked Sendable {
    private let lock = NSLock()
    private var storedError: Error?

    func record(_ error: Error) { lock.withLock { storedError = error } }
    var error: Error? { lock.withLock { storedError } }
}

/// 仅 C/D 跨线程测试桥。被调对象的 nativeCallLock 串行 push/destroy，callback 的
/// 可变断言状态分别由下列锁槽保护；本盒不向生产 API 宣称任意 receiver 都可 Sendable。
final class NativeParserPushBox: @unchecked Sendable {
    private let handle: LiveFFmpegParserHandle

    init(handle: LiveFFmpegParserHandle) { self.handle = handle }

    func push(_ bytes: Data, pts: Int64?, dts: Int64?, duration: Int64?) throws {
        try handle.push(bytes, pts: pts, dts: dts, duration: duration)
    }
}

final class ParserReceivedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue = 0

    func increment() { lock.withLock { storedValue += 1 } }
    var value: Int { lock.withLock { storedValue } }
}

final class ParserReceivedData: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValues: [Data] = []

    func append(_ value: Data) { lock.withLock { storedValues.append(value) } }
    var values: [Data] { lock.withLock { storedValues } }
}

final class ParameterSetEntryResult: @unchecked Sendable {
    private let lock = NSLock()
    private var storedEntry: HLSVideoParameterSetRetention.Entry?
    private var storedError: Error?

    func record(_ entry: HLSVideoParameterSetRetention.Entry) {
        lock.withLock { storedEntry = entry }
    }

    func record(_ error: Error) { lock.withLock { storedError = error } }
    var entry: HLSVideoParameterSetRetention.Entry? { lock.withLock { storedEntry } }
    var error: Error? { lock.withLock { storedError } }
}

/// Span 不可直接构造 Data；此 helper 在测试中逐字节复制，且只在借用闭包内读取。
func copiedData(_ bytes: borrowing Span<UInt8>) -> Data {
    var copied = Data()
    copied.reserveCapacity(bytes.count)
    for index in 0..<bytes.count { copied.append(bytes[index]) }
    return copied
}
