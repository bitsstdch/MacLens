// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Darwin

/// Run a local, read-only utility. All callers use an absolute binary path and separate arguments.
func runCommand(_ path: String, _ arguments: [String], timeout: Double = 20) -> Data? {
    let task = Process()
    let channel = Pipe()
    task.executableURL = URL(fileURLWithPath: path)
    task.arguments = arguments
    task.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "C", "LANG": "C"]) { _, new in new }
    task.standardInput = FileHandle.nullDevice
    task.standardOutput = channel
    task.standardError = FileHandle.nullDevice
    do { try task.run() } catch { return nil }
    let cancel = DispatchWorkItem {
        guard task.isRunning else { return }
        task.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
            if task.isRunning { _ = kill(task.processIdentifier, SIGKILL) }
        }
    }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: cancel)
    let data = try? channel.fileHandleForReading.readToEnd()
    task.waitUntilExit()
    cancel.cancel()
    guard task.terminationStatus == 0 else { return nil }
    return data
}

func profiler(_ type: String, timeout: Double = 25) -> [[String: Any]] {
    guard let data = runCommand("/usr/sbin/system_profiler", ["-json", type], timeout: timeout),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
    return object[type] as? [[String: Any]] ?? []
}

func registry(_ arguments: [String]) -> [[String: Any]] {
    guard let data = runCommand("/usr/sbin/ioreg", ["-a"] + arguments),
          let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else { return [] }
    return object as? [[String: Any]] ?? []
}

// Both pages in a refresh consume one immutable system report. A stalled
// Bluetooth or audio reporter cannot suppress the CPU, GPU or memory results.
final class DisplaySnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [[String:Any]]?
    func load() -> [[String:Any]] {
        lock.lock()
        defer { lock.unlock() }
        if let rows { return rows }
        let result = profiler("SPDisplaysDataType",timeout:8)
        rows = result
        return result
    }
}
