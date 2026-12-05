// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Foundation

/// 统一的视频/音频测试码流位写入器，替代分散在多个 HLS 测试文件中的重复 BitWriter 实现。
struct BitstreamTestWriter {
    private var bytes: [UInt8] = []
    private var current: UInt8 = 0
    private var usedBits = 0

    mutating func write(_ value: UInt64, count: Int) {
        precondition((0...64).contains(count))
        for shift in stride(from: count - 1, through: 0, by: -1) {
            current = (current << 1) | UInt8((value >> UInt64(shift)) & 1)
            usedBits += 1
            if usedBits == 8 {
                bytes.append(current)
                current = 0
                usedBits = 0
            }
        }
    }

    mutating func write(_ value: UInt32, bitCount: Int) {
        write(UInt64(value), count: bitCount)
    }

    mutating func writeUE(_ value: UInt32) {
        let codeNum = UInt64(value) + 1
        let bitCount = 64 - codeNum.leadingZeroBitCount
        if bitCount > 1 { write(0, count: bitCount - 1) }
        write(codeNum, count: bitCount)
    }

    mutating func writeSE(_ value: Int32) {
        let magnitude = UInt64(value >= 0 ? Int64(value) : -Int64(value))
        let codeNum = value > 0 ? magnitude * 2 - 1 : magnitude * 2
        precondition(codeNum <= UInt64(UInt32.max))
        writeUE(UInt32(codeNum))
    }

    mutating func finishRBSP() -> Data {
        write(1, count: 1)
        if usedBits != 0 { write(0, count: 8 - usedBits) }
        return Data(bytes)
    }

    var byteAlignedData: Data {
        if usedBits == 0 { return Data(bytes) }
        return Data(bytes + [current << UInt8(8 - usedBits)])
    }

    func data(paddedTo byteCount: Int) -> Data {
        let currentData = byteAlignedData
        precondition(currentData.count <= byteCount)
        return currentData + Data(repeating: 0, count: byteCount - currentData.count)
    }

    static func escapeRBSP(_ rbsp: Data) -> Data {
        var result = Data()
        var zeroCount = 0
        for byte in rbsp {
            if zeroCount >= 2, byte <= 3 {
                result.append(3)
                zeroCount = 0
            }
            result.append(byte)
            zeroCount = byte == 0 ? zeroCount + 1 : 0
        }
        return result
    }

    static func makeH264NAL(header: UInt8, rbsp: Data) -> Data {
        Data([header]) + escapeRBSP(rbsp)
    }

    static func makeHEVCNAL(type: UInt8, rbsp: Data) -> Data {
        Data([type << 1, 0x01]) + escapeRBSP(rbsp)
    }

    static func annexB(_ units: [Data]) -> Data {
        var result = Data()
        for unit in units {
            result.append(contentsOf: [0, 0, 0, 1])
            result.append(unit)
        }
        return result
    }

    static func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var encoded = value.bigEndian
        Swift.withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
    }
}
