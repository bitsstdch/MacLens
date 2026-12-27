// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Darwin

/// Keep a baseline for intervals when IOReport cannot supply CPU energy.
/// A process sum is partial and is never scaled up to a host estimate.
struct CPUSupplement {
    fileprivate struct Reading {
        let started: UInt64
        let nanojoules: UInt64
    }
    fileprivate typealias Processes = [pid_t: Reading]
    fileprivate typealias Result = (hostWatts: Double?, processWatts: Double?, matched: Int)
    private var time: TimeInterval?
    private var host: UInt64?
    private var processes = Processes()
    private var hostStalled = false
    private var processesStalled = false

    mutating func read() -> (hostWatts: Double?, processWatts: Double?, matched: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        return advance(at: now, energy: Self.hostEnergy(), collect: Self.processEnergy)
    }

    private static func hostEnergy() -> UInt64? {
        #if os(macOS) && arch(arm64)
        // HOST_CPU_COUNTERS_INFO (8) is absent from older SDKs. Its ABI is
        // six UInt64s: user, system, idle, cycles, instructions, energy_nj.
        // An older kernel may reject this flavor even on a recent SDK.
        let port = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, port) }
        var values = [UInt64](repeating: 0, count: 6)
        let words = values.count * MemoryLayout<UInt64>.stride / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(words)
        let result = values.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress!.withMemoryRebound(to: integer_t.self, capacity: words) {
                host_statistics64(port, 8, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, count == words, values[5] > 0 else { return nil }
        return values[5]
        #else
        return nil
        #endif
    }

    #if os(macOS) && arch(arm64)
    private static func process(_ pid: pid_t) -> Reading? {
        // v5 lacks the CPU energy counter. ri_penergy_nj is a subset of
        // ri_energy_nj. Never add them or use billed energy in its place.
        #if compiler(>=6.0)
        var info = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
            }
        }
        guard result == 0, info.ri_proc_start_abstime > 0, info.ri_energy_nj > 0 else { return nil }
        return Reading(started: info.ri_proc_start_abstime, nanojoules: info.ri_energy_nj)
        #else
        // An SDK without the v6 declaration can still query flavor 6.
        // Its fixed ABI uses 58 UInt64 words, including the leading UUID.
        var words = [UInt64](repeating: 0, count: 58)
        let result = words.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress!.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, 6, $0)
            }
        }
        guard result == 0, words[10] > 0, words[42] > 0 else { return nil }
        return Reading(started: words[10], nanojoules: words[42])
        #endif
    }
    #endif

    private static func processEnergy() -> Processes {
        #if os(macOS) && arch(arm64)
        // Probe our own task first to avoid a full scan when v6 is unavailable.
        let own = getpid()
        guard let probe = process(own) else { return [:] }
        var capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0 else { return [:] }
        capacity += 64
        for _ in 0..<3 {
            guard capacity <= 1_048_576 else { return [:] }
            var pids = [pid_t](repeating: 0, count: capacity)
            let n = pids.withUnsafeMutableBytes { Int(proc_listallpids($0.baseAddress, Int32($0.count))) }
            guard n > 0 else { return [:] }
            if n >= capacity { capacity *= 2; continue }
            var snapshot = Processes()
            snapshot.reserveCapacity(n)
            for pid in pids.prefix(n) where pid > 0 {
                if let reading = pid == own ? probe : process(pid) { snapshot[pid] = reading }
            }
            return snapshot
        }
        #endif
        return [:]
    }

    fileprivate mutating func advance(at now: TimeInterval, energy: UInt64?, collect: () -> Processes) -> Result {
        let empty: Result = (nil, nil, 0)
        let oldHost = host
        let dt = time.map { now - $0 } ?? 0
        let valid = (0.2...6.5).contains(dt)
        time = now
        host = energy.flatMap { $0 > 0 ? $0 : nil }
        let wasStalled = hostStalled
        hostStalled = host != nil && host == oldHost

        // No process enumeration while a host counter is warming up or
        // producing valid deltas. After a freeze discard the catch-up delta.
        if let energy = host, let previous = oldHost, valid, !wasStalled, energy > previous,
           let watts = Self.watts(energy - previous, dt) {
            processes = [:]
            processesStalled = false
            return (watts, nil, 0)
        }
        if host != nil && oldHost == nil && processes.isEmpty {
            processesStalled = false
            return empty
        }

        let before = processes
        processes = collect()
        let recovered = processesStalled
        processesStalled = false
        guard valid, !before.isEmpty, !processes.isEmpty else { return empty }
        var total: UInt64 = 0
        var matched = 0
        for (pid, entry) in processes {
            guard let previous = before[pid], entry.started == previous.started,
                  entry.nanojoules >= previous.nanojoules else { continue }
            let (sum, overflow) = total.addingReportingOverflow(entry.nanojoules - previous.nanojoules)
            guard !overflow else { return empty }
            matched += 1
            total = sum
        }
        processesStalled = matched > 0 && total == 0
        guard !recovered, let watts = Self.watts(total, dt) else { return empty }
        return (nil, watts, matched)
    }

    private static func watts(_ nanojoules: UInt64, _ seconds: TimeInterval) -> Double? {
        let power = Double(nanojoules) * 1e-9 / seconds
        return power.isFinite && power > 0 && power <= 1500 ? power : nil
    }
}

#if DIAGNOSTICS
func verifyCPUSupplement() {
    typealias Sample = CPUSupplement.Reading
    var meter = CPUSupplement()
    let j: UInt64 = 1_000_000_000
    func host(_ t: Double, _ e: UInt64) -> Double? {
        meter.advance(at: t, energy: e * j) { [:] }.hostWatts
    }
    precondition(meter.advance(at: 0, energy: j) { fatalError("Unexpected process scan") }.hostWatts == nil)
    precondition(meter.advance(at: 2, energy: 9*j) { fatalError("Unexpected process scan") }.hostWatts == 4)
    precondition(host(4, 9) == nil && host(6, 90) == nil && host(8, 96) == 3)
    precondition(host(10, 2) == nil && host(18, 60) == nil && host(18.1, 62) == nil)
    precondition(host(20, 10000) == nil)

    meter = CPUSupplement()
    func sample(_ t: Double, _ list: CPUSupplement.Processes) -> CPUSupplement.Result {
        meter.advance(at: t, energy: nil) { list }
    }
    func task(_ n: UInt64, _ start: UInt64 = 10) -> Sample { Sample(started: start, nanojoules: n*j) }
    precondition(sample(0, [1:task(1), 2:task(3), 3:task(8), 4:task(3)]).processWatts == nil)
    let a = sample(2, [1:task(6), 2:task(40, 20), 3:task(2), 4:task(4), 5:task(12)])
    precondition(a.hostWatts == nil && a.processWatts == 3 && a.matched == 2)
    precondition(sample(4, [1:task(6)]).processWatts == nil)
    precondition(sample(6, [1:task(18)]).processWatts == nil)
    precondition(sample(8, [1:task(20)]).processWatts == 1)
    precondition(sample(10, [:]).processWatts == nil && sample(12, [1:task(21)]).processWatts == nil)
    precondition(sample(22, [1:task(40)]).processWatts == nil)
    precondition(sample(24, [1:task(45,30)]).processWatts == nil)
    print("PASS CPU host and process counters")
}
#endif
