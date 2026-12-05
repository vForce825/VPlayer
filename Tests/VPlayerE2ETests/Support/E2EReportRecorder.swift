// SPDX-FileCopyrightText: 2026 VPlayer contributors
// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileComment: Apple App Store distribution is additionally permitted by LICENSE.APPSTORE-EXCEPTION.

import Darwin
import Darwin.Mach
import Foundation

struct E2EReportEntry: Codable, Sendable {
    let suite: String
    let testCase: String
    let status: String
    let durationSeconds: Double
    let metrics: [String: String]
    let notes: [String]
    let timestampISO8601: String
}

final class E2EReportRecorder: @unchecked Sendable {
    static let shared = E2EReportRecorder()
    private let lock = NSLock()

    private init() {}

    func record(
        suite: String,
        testCase: String,
        status: String,
        durationSeconds: Double,
        metrics: [String: String] = [:],
        notes: [String] = []
    ) {
        let formatter = ISO8601DateFormatter()
        let entry = E2EReportEntry(
            suite: suite,
            testCase: testCase,
            status: status,
            durationSeconds: (durationSeconds * 1_000).rounded() / 1_000,
            metrics: metrics,
            notes: notes,
            timestampISO8601: formatter.string(from: Date())
        )
        guard let data = try? JSONEncoder().encode(entry),
              var line = String(data: data, encoding: .utf8) else { return }
        line.append("\n")

        lock.withLock {
            guard let path = ProcessInfo.processInfo.environment["VPLAYER_E2E_REPORT_PATH"],
                  !path.isEmpty else { return }
            let url = URL(fileURLWithPath: path)
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: path) {
                FileManager.default.createFile(atPath: path, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        }
    }

    static func currentResidentMemoryBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return info.phys_footprint
    }

    static func openFileDescriptorCount() -> Int {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd") else {
            return -1
        }
        return entries.count
    }

    static func formatMegabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
    }
}
