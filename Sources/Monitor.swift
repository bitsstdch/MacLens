// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation
import AppKit
import Darwin

enum Meter: String, CaseIterable, Identifiable {
    case system = "整机负载", input = "直流输入", battery = "电池净功率", cpu = "CPU", cpuEstimate = "CPU 估算", gpu = "GPU", dram = "DRAM", ane = "ANE"
    var id: String { rawValue }
    var key: KeyPath<PowerSample,Double?> {
        switch self {
        case .system: return \.system
        case .input: return \.input
        case .battery: return \.battery
        case .cpu: return \.cpu
        case .cpuEstimate: return \.cpuProcessEstimate
        case .gpu: return \.gpu
        case .dram: return \.dram
        case .ane: return \.ane
        }
    }
    var component: Bool { [.cpu, .cpuEstimate, .gpu, .dram, .ane].contains(self) }
}
struct TelemetryChannels {
    // Whole-machine power remains visible even without data. Show a CPU
    // placeholder while acquiring the first baseline or if no source works.
    var available: [Meter] = [.system]
    var hasBattery = false
    init(_ samples: [PowerSample]) {
        guard let latest = samples.last else { return }
        hasBattery = latest.batteryInstalled ?? (latest.percent != nil || latest.battery != nil)
        available = Meter.allCases.filter { m in
            if m == .system { return true }
            if m == .cpu && latest.cpuSource != nil && latest.cpu == nil &&
                !samples.reversed().contains(where: { $0.cpuProcessEstimate != nil }) { return true }
            if m == .battery && !hasBattery { return false }
            return samples.reversed().contains { $0[keyPath:m.key] != nil }
        }
    }
}

struct PowerStats {
    var current: Double?
    var peak: Double?
    var minimum: Double?
    var avg: Double?
    var duration: Double = 0
    var wattHours: Double? { avg.map { $0 * duration / 3600 } }
    init(_ series: [PowerSample], _ meter: Meter, seconds: Int) {
        guard let last = series.last else { return }
        let key = meter.key
        current = last[keyPath: key]
        let start = last.date.addingTimeInterval(-Double(seconds))
        var next: PowerSample?
        var wattSeconds = 0.0
        for s in series.reversed() {
            if let value = s[keyPath: key], s.date >= start {
                peak = max(value, peak ?? value)
                minimum = min(value, minimum ?? value)
            }
            if let n = next, let v1 = n[keyPath: key], let v0 = s[keyPath: key] ?? (meter.component && !s.source.isEmpty ? v1 : nil) {
                let gap = n.date.timeIntervalSince(s.date)
                if gap > 0 && gap < 6.5 && (meter != .system || n.source == s.source) {
                    let span = min(gap, max(0, n.date.timeIntervalSince(start)))
                    // Component counters report the mean over the preceding interval.
                    let mean = meter.component ? v1 : v1 + (v0 - v1) * span / (2 * gap)
                    wattSeconds += mean * span
                    duration += span
                }
            }
            if s.date <= start { break }
            next = s
        }
        if duration > 0 { avg = wattSeconds / duration }
    }
}

struct Usage {
    var busy: Double?
    var activeGiB: Double?
    var wiredGiB: Double?
    var compressedGiB: Double?
    var thermal = "—"
}

private final class MachineMonitor {
    var previous: [UInt32]?
    func read() -> Usage {
        var result = Usage()
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var ticks = [UInt32](repeating: 0, count: 4)
        var count = mach_msg_type_number_t(ticks.count)
        let status = ticks.withUnsafeMutableBytes {
            host_statistics(host, HOST_CPU_LOAD_INFO, $0.baseAddress!.assumingMemoryBound(to: integer_t.self), &count)
        }
        if status == KERN_SUCCESS {
            if let prev = previous {
                let diffs = zip(ticks, prev).map { Double($0 &- $1) }
                let total = diffs.reduce(0, +)
                if total > 0 { result.busy = max(0, 100 * (1 - diffs[Int(CPU_STATE_IDLE)]/total)) }
            }
            previous = ticks
        }
        var vm = vm_statistics64_data_t()
        var length = mach_msg_type_number_t(MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.stride)
        let ret = withUnsafeMutablePointer(to: &vm) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(length)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &length)
            }
        }
        if ret == KERN_SUCCESS {
            let factor = Double(vm_kernel_page_size) / 1073741824
            result.activeGiB = Double(vm.active_count)*factor
            result.wiredGiB = Double(vm.wire_count)*factor
            result.compressedGiB = Double(vm.compressor_page_count)*factor
        }
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: result.thermal = "正常"
        case .fair: result.thermal = "温热"
        case .serious: result.thermal = "较热"
        case .critical: result.thermal = "过热"
        @unknown default: break
        }
        return result
    }
}

final class Monitor: ObservableObject {
    @Published private(set) var series = [PowerSample]()
    @Published private(set) var usage = Usage()
    @Published private(set) var paused = false
    private(set) var capabilities = TelemetryChannels([])
    @Published var period = 60
    @Published var meter = Meter.system
    private var timer: Timer?
    private let queue = DispatchQueue(label: "local.maclens.telemetry", qos: .utility)
    private let machine = MachineMonitor()
    private var busy = false
    private var epoch = 0
    private var suspended = false
    private var tokens = [NSObjectProtocol]()
    weak var inventory: Inventory?
    var last: PowerSample { series.last ?? PowerSample() }
    func stats(_ meter: Meter, _ secs: Int? = nil) -> PowerStats { PowerStats(series, meter, seconds: secs ?? period) }
    func start(_ inventory: Inventory) {
        guard timer == nil else { return }
        self.inventory = inventory
        let notification = NSWorkspace.shared.notificationCenter
        tokens.append(notification.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.suspended = true
            self?.epoch += 1
        })
        tokens.append(notification.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.suspended = false
            self?.epoch += 1
            self?.tick()
        })
        tick()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        timer.tolerance = 0.12
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
    func pause() {
        epoch += 1
        paused.toggle()
        if !paused { tick() }
    }
    #if DIAGNOSTICS
    func simulate(_ values: [PowerSample]) {
        series = values
        capabilities = TelemetryChannels(values)
    }
    #endif
    private var acceptedEpoch = 0
    func tick() {
        guard !paused && !suspended && !busy else { return }
        busy = true
        let generation = epoch
        queue.async { [self] in
            let sample = readPower(generation:generation)
            let state = machine.read()
            DispatchQueue.main.async { [self] in
                busy = false
                guard generation == epoch else { return }
                let old = series.last
                if let prev = old?.external, let cur = sample.external, prev != cur {
                    inventory?.schedule([.power, .thunderbolt])
                }
                let dt = old.map { sample.date.timeIntervalSince($0.date) } ?? 0
                var s = sample
                if acceptedEpoch != generation || dt >= 6.5 || dt < 0 {
                    s.cpuProcessEstimate = nil; s.cpuProcessCount = nil
                    s.cpuSource = "等待第二次采样"
                    s.cpu = nil; s.gpu = nil; s.dram = nil; s.ane = nil
                    if dt < 0 { series.removeAll() }
                    else if let old {
                        series.append(PowerSample(date: old.date.addingTimeInterval(dt * 0.5)))
                    }
                }
                // A change in whole-machine sensor does not interrupt CPU
                // counters. PowerStats checks whole-machine provenance separately.
                acceptedEpoch = generation
                if let oldest = series.first, s.date.timeIntervalSince(oldest.date) > 21605 {
                    series.removeAll { s.date.timeIntervalSince($0.date) > 21600 }
                }
                usage = state
                series.append(s)
                capabilities = TelemetryChannels(series)
                if meter == .cpu && s.cpu == nil && s.cpuProcessEstimate != nil { meter = .cpuEstimate }
                if meter == .cpuEstimate && s.cpuProcessEstimate == nil && s.cpu != nil { meter = .cpu }
                if !capabilities.available.contains(meter) { meter = .system }
            }
        }
    }
}
