// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation
import IOKit
import IOKit.ps
import Darwin

// SMC protocol: the only two operations used by this reader are getKeyInfo (9)
// and readBytes (5). No fan control, charger commands, or persistent changes.
private final class PowerSMC {
    private var connection: io_connect_t = 0

    init?() {
        let service = IOServiceGetMatchingService(mach_port_t(0), IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
    }

    deinit { if connection != 0 { IOServiceClose(connection) } }

    private func code(_ s: String) -> UInt32 {
        s.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    // Fixed wire offsets avoid depending on the layout of a Swift struct.
    private func value(_ key: String) -> (type: UInt32, data: Data)? {
        guard key.utf8.count == 4 else { return nil }
        var request = Data(count: 80), reply = Data(count: 80)
        request.withUnsafeMutableBytes { $0.storeBytes(of: code(key), as: UInt32.self) }
        func invoke() -> Bool {
            var length = 80
            let result = request.withUnsafeBytes { src in
                reply.withUnsafeMutableBytes { dst in
                    IOConnectCallStructMethod(connection, 2, src.baseAddress, src.count, dst.baseAddress, &length)
                }
            }
            return result == KERN_SUCCESS && length == 80 && reply[40] == 0
        }
        request[42] = 9
        guard invoke() else { return nil }
        let size = reply.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 28, as: UInt32.self) }
        let type = reply.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 32, as: UInt32.self) }
        guard (1...32).contains(size) else { return nil }
        request[42] = 5
        request.withUnsafeMutableBytes { $0.storeBytes(of: size, toByteOffset: 28, as: UInt32.self) }
        guard invoke() else { return nil }
        return (type, reply.subdata(in: 48..<(48 + Int(size))))
    }

    func float(_ key: String, within range: ClosedRange<Double>) -> Double? {
        guard let v = value(key), v.type == code("flt "), v.data.count == 4 else { return nil }
        let result = Double(v.data.withUnsafeBytes { $0.loadUnaligned(as: Float.self) })
        return result.isFinite && range.contains(result) ? result : nil
    }

    var fanCount: Int {
        guard let v = value("FNum"), v.data.count == 1, v.data[0] <= 10 else { return 0 }
        return Int(v.data[0])
    }

    var batteryWatts: Double? {
        // Apple Silicon exposes signed little-endian mW at B0AP. Cross-check
        // against mV × mA, since Intel and future SMC layouts can differ.
        #if arch(arm64)
        guard let volts = value("B0AV")?.data, volts.count == 2,
              let amps = value("B0AC")?.data, amps.count == 2 else { return nil }
        let v = Double(volts.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }) / 1000
        let a = Double(amps.withUnsafeBytes { $0.loadUnaligned(as: Int16.self) }) / 1000
        guard (3...25).contains(v), abs(a) < 25 else { return nil }
        if let data = value("B0AP")?.data, data.count == 4 {
            let w = Double(data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }) / 1000
            if abs(w - v * a) < 0.5 { return w }
        }
        return v * a
        #else
        return nil
        #endif
    }
}

// Subscribe only to scalar energy channels actually advertised by this Mac.
// Published driver/channel IDs distinguish dies and survive changes in ordering.
// Unknown units, duplicate totals, flat counters and reset intervals are omitted.
private final class PowerEnergy {
    typealias Copy = @convention(c) (UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
    typealias Subscribe = @convention(c) (UnsafeRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> Unmanaged<CFTypeRef>?
    typealias Sample = @convention(c) (CFTypeRef, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    typealias Label = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    typealias Format = @convention(c) (CFDictionary) -> UInt8
    typealias Identifier = @convention(c) (CFDictionary) -> UInt64
    typealias Number = @convention(c) (CFDictionary, Int32) -> Int64
    private let sample: Sample, number: Number, driverID: Identifier, channelID: Identifier
    private let channels: CFMutableDictionary
    private let subscription: CFTypeRef

    private struct Key: Hashable {
        let driver: UInt64
        let channel: UInt64
    }
    private struct Counter {
        let key: Key
        let component: String
        let subunit: String
        let die: UInt?
        let scale: Double
        let priority: Int
    }
    private let counters: [String: [[Counter]]]
    private var previous: (time: TimeInterval, values: [Key: Int64])?
    private var stalled = Set<Key>()

    private static func scale(_ unit: String) -> Double? {
        switch unit.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "J": return 1
        case "mJ": return 1e-3
        case "uJ", "µJ", "μJ": return 1e-6
        case "nJ": return 1e-9
        case "pJ": return 1e-12
        default: return nil
        }
    }

    private static func canonical(_ label: String) -> String {
        var name = label.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if name.hasSuffix(" ENERGY") || name.hasSuffix("_ENERGY") { name.removeLast(7) }
        return name
    }

    private static func dieChannel(_ value: String) -> (id: UInt, name: String)? {
        guard value.hasPrefix("DIE_") else { return nil }
        let parts = value.split(separator: "_", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[1].allSatisfy({ $0.isNumber }),
              let id = UInt(parts[1]), !parts[2].isEmpty else { return nil }
        return (id, String(parts[2]))
    }

    private static func component(_ name: String) -> (part: String, index: UInt?)? {
        for part in ["CPU", "GPU", "ANE", "DRAM"] where name.hasPrefix(part) {
            let tail = name.dropFirst(part.count)
            if tail.isEmpty { return (part, nil) }
            if tail.allSatisfy({ $0.isNumber }), let index = UInt(tail) { return (part, index) }
        }
        return nil
    }

    private static func identify(_ label: String, _ key: Key, _ scale: Double,
                                 clusters: Set<String>) -> Counter? {
        let fullName = canonical(label)
        let qualified = dieChannel(fullName)
        let die = qualified?.id
        let name = qualified?.name ?? fullName
        // Only count cluster totals corroborated by CPU complex performance
        // channels. Never add per-core, SRAM or DTL values to a cluster.
        if clusters.contains(fullName) && clusterName(name) {
            return Counter(key:key, component:"CPU", subunit:fullName, die:die, scale:scale, priority:4)
        }
        guard let (part, index) = component(name) else { return nil }
        let rank = (index == nil ? 0 : 2) + (die == nil ? 0 : 1)
        let subunit = (die.map(String.init) ?? "") + "_" + (index.map(String.init) ?? "")
        return Counter(key:key, component:part, subunit:subunit, die:die, scale:scale, priority:rank)
    }

    private static func clusterName(_ name: String) -> Bool {
        guard let first = name.first, first.isLetter, name.dropFirst().hasPrefix("CPU") else { return false }
        return name.count == 4 || name.dropFirst(4).allSatisfy { $0.isNumber }
    }

    private static func alternatives(_ choices: [Counter], clusters: Set<String>, dies: Set<UInt>) -> [[Counter]] {
        let groups = Dictionary(grouping: choices, by: \.priority)
        return groups.keys.sorted().compactMap { rank -> [Counter]? in
            guard let group = groups[rank] else { return nil }
            let names = Set(group.map(\.subunit))
            guard names.count == group.count, rank != 0 || group.count == 1,
                  rank != 4 || names == clusters else { return nil }
            // Only compare die-qualified readings. A global total or an
            // unqualified cluster set is still a valid independent fallback.
            let covered = Set(group.compactMap(\.die))
            if !covered.isEmpty && (covered != dies || group.contains { $0.die == nil }) { return nil }
            return group
        }
    }

    init?() {
        guard let lib = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW | RTLD_LOCAL) else { return nil }
        func load<F>(_ symbol: String, _ type: F.Type) -> F? {
            guard let p = dlsym(lib, symbol) else { return nil }
            return unsafeBitCast(p, to: type)
        }
        guard let copy = load("IOReportCopyAllChannels", Copy.self),
              let subscribe = load("IOReportCreateSubscription", Subscribe.self),
              let sample = load("IOReportCreateSamples", Sample.self),
              let name = load("IOReportChannelGetChannelName", Label.self),
              let unit = load("IOReportChannelGetUnitLabel", Label.self),
              let format = load("IOReportChannelGetFormat", Format.self),
              let did = load("IOReportChannelGetDriverID", Identifier.self),
              let cid = load("IOReportChannelGetChannelID", Identifier.self),
              let number = load("IOReportSimpleGetIntegerValue", Number.self),
              let source = copy(0, 0)?.takeRetainedValue(),
              let all = (source as NSDictionary)["IOReportChannels"] as? [NSDictionary] else { return nil }

        // Discover a complete cluster set on this machine rather than assuming
        // any particular combination of efficiency and performance cores.
        var clusters = Set<String>(), dies = Set<UInt>()
        let subgroup = load("IOReportChannelGetSubGroup", Label.self)
        for entry in all {
            let c = entry as CFDictionary
            guard let label = name(c)?.takeUnretainedValue() as String? else { continue }
            let key = Self.canonical(label)
            let qualified = Self.dieChannel(key)
            let body = qualified?.name ?? key
            let cluster = Self.clusterName(body)
            // Discover die IDs before discarding counters with unsupported
            // units or formats. Neither die count nor numbering is assumed.
            if let id = qualified?.id, cluster || Self.component(body) != nil { dies.insert(id) }
            if cluster, let subgroup,
               subgroup(c)?.takeUnretainedValue() as String? == "CPU Complex Performance States" {
                clusters.insert(key)
            }
        }
        var records: [Key: NSDictionary] = [:]
        var available: [String: [Counter]] = [:]
        for entry in all {
            let c = entry as CFDictionary
            guard format(c) == 1, let u = unit(c)?.takeUnretainedValue() as String?,
                  let scale = Self.scale(u), let label = name(c)?.takeUnretainedValue() as String? else { continue }
            let key = Key(driver: did(c), channel: cid(c))
            guard records[key] == nil, let counter = Self.identify(label, key, scale, clusters: clusters) else { continue }
            records[key] = entry
            available[counter.component, default: []].append(counter)
        }
        var selected: [String: [[Counter]]] = [:]
        let list = NSMutableArray()
        for (part, choices) in available {
            let sets = Self.alternatives(choices, clusters: clusters, dies: dies)
            guard !sets.isEmpty else { continue }
            selected[part] = part == "CPU" ? sets : [sets[0]]
            for c in (selected[part] ?? []).flatMap({ $0 }) {
                if let record = records[c.key] { list.add(record) }
            }
        }
        guard list.count > 0 else { return nil }
        let request = NSMutableDictionary()
        request["IOReportChannels"] = list
        var result: Unmanaged<CFMutableDictionary>?
        let sub = subscribe(nil, request as CFMutableDictionary, &result, 0, nil)?.takeRetainedValue()
        guard let accepted = result?.takeRetainedValue(), let sub,
              let actual = (accepted as NSDictionary)["IOReportChannels"] as? [NSDictionary], !actual.isEmpty else { return nil }
        let good = Set(actual.map { Key(driver: did($0 as CFDictionary), channel: cid($0 as CFDictionary)) })
        counters = selected.mapValues { sets in
            sets.filter { set in set.allSatisfy { good.contains($0.key) } }
        }.filter { !$0.value.isEmpty }
        guard !counters.isEmpty else { return nil }
        (subscription, channels) = (sub, accepted)
        self.driverID = did
        self.channelID = cid
        self.sample = sample
        self.number = number
    }

    func reset() {
        previous = nil
        stalled.removeAll()
    }

    func fill(_ result: inout PowerSample) {
        let t = ProcessInfo.processInfo.systemUptime
        if let last = previous, (0..<0.2).contains(t - last.time) { return }
        guard let samples = sample(subscription, channels, nil)?.takeRetainedValue(),
              let list = (samples as NSDictionary)["IOReportChannels"] as? [NSDictionary] else {
            previous = nil
            stalled.removeAll()
            return
        }
        var values: [Key: Int64] = [:]
        for item in list {
            let c = item as CFDictionary
            let raw = number(c, 0)
            if raw >= 0 { values[Key(driver: driverID(c), channel: channelID(c))] = raw }
        }
        let baseline = previous
        previous = (t, values)
        guard let old = baseline, (0.2...6.5).contains(t - old.time) else {
            stalled.removeAll()
            return
        }
        for (part, sets) in counters {
            // Evaluate all candidates to keep a valid baseline for a fallback.
            // Select just one non-overlapping source per interval.
            var chosen: (Double, Int)?
            for set in sets {
                guard let first = set.first else { continue }
                let watts = Self.interval(set, old.values, values, t - old.time, stalled: &stalled)
                if chosen == nil, let watts { chosen = (watts, first.priority) }
            }
            guard let (watts, rank) = chosen else { continue }
            switch part {
            case "CPU":
                result.cpu = watts
                result.cpuSource = ["IOReport · CPU 总量", "IOReport · 各裸片 CPU",
                                    "IOReport · CPU 分项", "IOReport · 各裸片 CPU 分项",
                                    "IOReport · CPU 簇合计"][rank]
            case "GPU": result.gpu = watts
            case "DRAM": result.dram = watts
            case "ANE": result.ane = watts
            default: break
            }
        }
    }

    private static func interval(_ set: [Counter], _ old: [Key:Int64], _ new: [Key:Int64],
                                 _ seconds: Double, stalled: inout Set<Key>) -> Double? {
        guard let first = set.first, (0.2...6.5).contains(seconds) else { return nil }
        var joules = 0.0
        for counter in set {
            guard let a = old[counter.key], let b = new[counter.key], a >= 0, b >= a else {
                stalled.remove(first.key)
                return nil
            }
            joules += Double(b - a) * counter.scale
        }
        // A driver waking up may deliver several intervals at once. Do not
        // convert that catch-up jump into a spike in a single two-second bin.
        if joules == 0 { stalled.insert(first.key); return nil }
        guard stalled.remove(first.key) == nil else { return nil }
        let watts = joules / seconds
        return watts.isFinite && watts <= 1500 ? watts : nil
    }

    #if DIAGNOSTICS
    static func verify() {
        let clusters: Set<String> = ["MCPU0", "MCPU1", "PCPU"]
        let labels = ["CPU Energy", "DIE_0_CPU Energy", "DIE_1_CPU Energy", "MCPU0", "MCPU1",
                      "PCPU", "MCPU0DTL00", "PCPU0_SRAM", "MCPU0_0", "CPU Usage"]
        func counter(_ index: Int, _ name: String) -> Counter? {
            identify(name, Key(driver:1,channel:UInt64(index)), 0.001, clusters:clusters)
        }
        let list = labels.enumerated().compactMap { counter($0.offset,$0.element) }
        let dies = Set(labels.compactMap { dieChannel(canonical($0))?.id })
        precondition(dies == [0, 1] && dieChannel("DIE__1_CPU") == nil)
        let sets = alternatives(list,clusters:clusters,dies:dies)
        precondition(list.count == 6 && sets.map(\.count) == [1,2,3])
        precondition(alternatives(Array(list.dropLast()), clusters:clusters,dies:dies).count == 2)
        precondition(alternatives(list + [counter(10,"CPU Energy")!],clusters:clusters,dies:dies).first?.count == 2)
        precondition(counter(1,"ECPU0") == nil && counter(2,"CPU0 Energy")?.priority == 2)
        precondition(scale("mJ") == 1e-3 && scale("µJ") == 1e-6 && scale("nJ") == 1e-9 && scale("W") == nil)

        // Missing die totals cannot outrank complete global or cluster counters.
        let partial = list.filter { $0.die != 1 }
        let fallback = alternatives(partial, clusters:clusters, dies:dies)
        precondition(fallback.compactMap { $0.first?.priority } == [0,4])
        precondition(alternatives([list[1]],clusters:[],dies:[0]).count == 1)
        precondition(alternatives([list[1]],clusters:[],dies:dies).isEmpty)
        let a = counter(20,"DIE_2_CPU0 Energy")!, b = counter(21,"DIE_5_CPU0 Energy")!
        precondition(alternatives([a],clusters:[],dies:[2,5]).isEmpty)
        precondition(alternatives([a,b],clusters:[],dies:[2,5]).first?.count == 2)
        precondition(alternatives([counter(22,"DIE_0_GPU Energy")!],clusters:[],dies:dies).isEmpty)
        let names: Set<String> = ["DIE_0_ECPU0","DIE_1_ECPU0"]
        let pairs = names.enumerated().compactMap {
            identify($0.element, Key(driver:2,channel:UInt64($0.offset)), 0.001, clusters:names)
        }
        precondition(alternatives(pairs,clusters:names,dies:dies).first?.count == 2)
        precondition(alternatives(pairs,clusters:names,dies:[0,1,2]).isEmpty)
        var stalled = Set<Key>()
        let old = Dictionary(uniqueKeysWithValues:list.map { ($0.key, Int64(10)) })
        var new = old.mapValues { $0 + 2000 }
        precondition(interval(sets[1],old,new,2,stalled:&stalled) == 2)
        precondition(interval(sets[2],old,new,2,stalled:&stalled) == 3)
        precondition(interval(sets[0],old,old,2,stalled:&stalled) == nil)
        precondition(interval(fallback[1],old,new,2,stalled:&stalled) == 3)
        precondition(interval(sets[0],old,new,2,stalled:&stalled) == nil)
        precondition(interval(sets[0],old,new,2,stalled:&stalled) == 1)
        precondition(interval(sets[0],new,old,2,stalled:&stalled) == nil)
        new[list[1].key] = nil
        precondition(interval(sets[1],old,new,2,stalled:&stalled) == nil)
        precondition(interval(sets[0],old,new,12,stalled:&stalled) == nil)
    }
    #endif
}

#if DIAGNOSTICS
func verifyPowerEnergy() { PowerEnergy.verify() }
#endif

private typealias PowerDict = [String: Any]

private extension Dictionary where Key == String, Value == Any {
    func pwNumber(_ key: String) -> Double? {
        guard let number = self[key] as? NSNumber else { return nil }
        return Double(number.int64Value)
    }
    func pwText(_ key: String) -> String? {
        if let s = self[key] as? String, !s.isEmpty { return s }
        return (self[key] as? NSNumber)?.stringValue
    }
    func pwDict(_ key: String) -> PowerDict { self[key] as? PowerDict ?? [:] }
    func pwList(_ key: String) -> [PowerDict] { self[key] as? [PowerDict] ?? [] }
    func pwBool(_ key: String) -> Bool? { (self[key] as? NSNumber)?.boolValue }
    func pwWatts(_ key: String) -> Double? {
        guard let n = pwNumber(key), abs(n) <= 1_500_000 else { return nil }
        return n / 1000
    }
}

private func smartBatteryProperties() -> PowerDict {
    let service = IOServiceGetMatchingService(mach_port_t(0), IOServiceMatching("AppleSmartBattery"))
    guard service != 0 else { return [:] }
    defer { IOObjectRelease(service) }
    var props: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS else { return [:] }
    return props?.takeRetainedValue() as? PowerDict ?? [:]
}

private func powerRegistry() -> PowerDict {
    var raw = smartBatteryProperties()
    guard raw.pwBool("BatteryInstalled") == nil else { return raw }
    // A UPS or an accessory battery must never be mistaken for an internal pack.
    guard let source = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(source)?.takeRetainedValue() as? [CFTypeRef] else {
        if let max = raw.pwNumber("MaxCapacity"), max > 0, !raw.pwDict("BatteryData").isEmpty {
            raw["BatteryInstalled"] = true
        }
        return raw
    }
    var complete = true
    for object in list {
        guard let info = IOPSGetPowerSourceDescription(source, object)?.takeUnretainedValue() as? PowerDict,
              let kind = info.pwText("Type") else { complete = false; continue }
        guard kind == "InternalBattery" else { continue }
        raw["BatteryInstalled"] = info.pwBool("Is Present") ?? true
        if raw.pwNumber("MaxCapacity") == nil || raw.pwNumber("CurrentCapacity") == nil {
            raw["MaxCapacity"] = info["Max Capacity"]
            raw["CurrentCapacity"] = info["Current Capacity"]
        }
        if raw["IsCharging"] == nil { raw["IsCharging"] = info["Is Charging"] }
        if raw["ExternalConnected"] == nil {
            switch info.pwText("Power Source State") {
            case "AC Power": raw["ExternalConnected"] = true
            case "Battery Power": raw["ExternalConnected"] = false
            default: break
            }
        }
        return raw
    }
    if complete { raw["BatteryInstalled"] = false }
    return raw
}

private func powerDCInput(_ raw: PowerDict, _ smc: PowerSMC?) -> Double? {
    let pack = raw.pwBool("BatteryInstalled") == true
    guard pack || !raw.pwDict("AdapterDetails").isEmpty else { return nil }
    if pack && raw.pwBool("ExternalConnected") == false { return 0 }
    let telemetry = raw.pwDict("PowerTelemetryData").pwWatts("SystemPowerIn")
    return smc?.float("PDTR", within: 0.001...1500) ?? telemetry.flatMap { $0 > 0 ? $0 : nil }
}

private func batteryPower(_ raw: PowerDict) -> Double? {
    let data = raw.pwDict("PowerTelemetryData")
    if let power = data.pwWatts("BatteryPower"), power != 0 {
        if raw.pwBool("ExternalConnected") == false { return -abs(power) }
        if let current = raw.pwNumber("InstantAmperage"), current < 0 { return -abs(power) }
        return power
    }
    if let v = raw.pwNumber("Voltage"), let a = raw.pwNumber("InstantAmperage") ?? raw.pwNumber("Amperage"),
       v > 0, v < 30_000, abs(a) < 40_000 { return v * a / 1_000_000 }
    return data.pwWatts("BatteryPower")
}

private func powerPercent(_ raw: PowerDict) -> Double? {
    guard let current = raw.pwNumber("CurrentCapacity"), let max = raw.pwNumber("MaxCapacity"),
          current >= 0, max > 0, current <= max else { return nil }
    return current * 100 / max
}

private final class PowerSampling: @unchecked Sendable {
    static let shared = PowerSampling()
    private let lock = NSLock()
    private let energy = PowerEnergy()
    private var supplement = CPUSupplement()

    private var generation: Int?
    private var trackEstimate = false
    func read(generation: Int) -> PowerSample {
        lock.lock()
        defer { lock.unlock() }
        let first = self.generation != generation
        if first {
            self.generation = generation
            energy?.reset()
            supplement = CPUSupplement()
        }
        let raw = powerRegistry()
        let data = raw.pwDict("PowerTelemetryData")
        let smc = PowerSMC()
        var s = PowerSample()
        s.batteryInstalled = raw.pwBool("BatteryInstalled")
        if s.batteryInstalled == true {
            s.percent = powerPercent(raw)
            s.external = raw.pwBool("ExternalConnected")
            s.battery = smc?.batteryWatts ?? batteryPower(raw)
        }
        s.input = powerDCInput(raw, smc)
        if let smc {
            s.cpuTemperature = smc.float("TCMb", within: 5...125)
            if s.cpuTemperature != nil { s.temperatureKey = "TCMb" }
            s.fans = (0..<smc.fanCount).compactMap { smc.float("F\($0)Ac", within: 0...30_000) }
        }
        if let w = smc?.float("PSTR", within: 0.01...1500) {
            s.system = w
            s.source = "SMC · PSTR"
            s.note = s.batteryInstalled == true ? "各传感器异步更新。" : "整机负载取自 SMC 传感器。"
        } else if let w = data.pwWatts("SystemLoad"), w > 0 {
            s.system = w
            s.source = "AppleSmartBattery · SystemLoad"
            s.note = "系统遥测刷新较慢，连续样本可能相同。"
        } else if s.external == false, let battery = s.battery, battery < 0 {
            s.system = -battery
            s.source = "电池放电估算"
            s.note = "按电池放电功率估计整机负载。"
        } else if let input = s.input, let battery = s.battery, input - battery > 0 {
            s.system = input - battery
            s.source = "输入与电池功率差值"
            s.note = "按直流输入减电池充电功率估算，读数可能不同步。"
        } else {
            s.source = "暂无整机读数"
            s.note = "当前设备未提供可用的整机功率数据。"
        }
        energy?.fill(&s)
        // Keep a warm baseline. If a total stops updating, the fallback must
        // measure the same two-second interval, not a gap spanning many ticks.
        let other = supplement.read()
        if s.cpu == nil {
            if let host = other.hostWatts {
                s.cpu = host
                s.cpuSource = "Mach · CPU 总能量"
            } else if other.processWatts != nil {
                trackEstimate = true
                s.cpuSource = "可读进程能量估算"
            } else {
                s.cpuSource = first ? "等待第二次采样" : "当前无有效 CPU 能量增量"
            }
        }
        // Once the fallback is needed, keep its independent series running
        // through intermittent IOReport recovery. The totals remain separate.
        if trackEstimate, let estimate = other.processWatts {
            s.cpuProcessEstimate = estimate
            s.cpuProcessCount = other.matched
        }
        if energy != nil { s.note += "IOReport 分项按能量差计算区间均值。" }
        if s.cpuProcessEstimate != nil {
            s.note += "CPU 估算仅统计两次均可读的进程，不含受限及已退出的任务，可能偏低。"
        }
        if let key = s.temperatureKey { s.note += "温度取自 \(key)。" }
        return s
    }
}

func readPower(generation: Int = 0) -> PowerSample { PowerSampling.shared.read(generation:generation) }

private func pwFormat(_ value: Double?, _ unit: String = "W", scale: Double = 1) -> String? {
    guard let value else { return nil }
    let n = value / scale
    let raw = String(format: "%.3f", n)
        .replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
    return raw + " " + unit
}

private func pwFields(_ values: [(String, String?)]) -> [HWField] {
    values.compactMap { key, value in
        value.map { HWField(key, $0, sensitive: key.contains("序列号")) }
    }
}

private func pwHex(_ value: Double?) -> String? {
    guard let value, value > 0, value <= Double(UInt32.max) else { return nil }
    return String(format: "0x%04X", UInt32(value))
}

private func powerBatteryNode(_ raw: PowerDict, _ report: PowerDict, _ smc: PowerSMC?) -> HWNode {
    let health = report.pwDict("sppower_battery_health_info")
    let model = report.pwDict("sppower_battery_model_info")
    let b = raw.pwDict("BatteryData")
    let status: String
    if raw.pwBool("FullyCharged") == true { status = "已充满" }
    else if raw.pwBool("IsCharging") == true { status = "正在充电" }
    else if raw.pwBool("ExternalConnected") == true { status = "已连接电源" }
    else if raw.pwBool("ExternalConnected") == false { status = "使用电池" }
    else { status = "电池信息" }
    let percent = powerPercent(raw).map { String(format: "%.0f%%", $0) } ?? ""
    let charging = raw.pwBool("IsCharging") == true
    let time = raw.pwNumber(charging ? "AvgTimeToFull" : "AvgTimeToEmpty")
    let healthText = health.pwText("sppower_battery_health")
    let temp = smc?.float("TB0T", within: -10...100) ?? raw.pwNumber("Temperature").map { $0 / 100 }
    var groups = [
        HWGroup("状态与健康", pwFields([
            ("供电状态", status), ("当前电量", percent.isEmpty ? nil : percent),
            ("健康状态", healthText == "Good" ? "正常" : healthText),
            ("最大容量 · macOS", health.pwText("sppower_battery_health_maximum_capacity")),
            ("循环次数", raw.pwText("CycleCount") ?? health.pwText("sppower_battery_cycle_count")),
            ("电池温度", temp.map { String(format: "%.1f °C", $0) }),
            (charging ? "预计充满时间" : "预计续航", time.flatMap { (1..<65535).contains($0) ? pwFormat($0, "分钟") : nil }),
            ("制造日期", model.pwText("sppower_battery_health_manufacture_date")),
            ("首次使用", model.pwText("sppower_battery_health_first_use")),
            ("固件版本", model.pwText("sppower_battery_firmware_version")),
            ("序列号", model.pwText("sppower_battery_serial_number") ?? raw.pwText("Serial")),
            ("组件数量", raw.pwText("BatteryPackCount"))
        ])),
        HWGroup("容量与电压 · 扫描时快照", pwFields([
            ("设计容量", pwFormat(b.pwNumber("DesignCapacity") ?? raw.pwNumber("DesignCapacity"), "mAh")),
            ("满充容量", pwFormat(b.pwNumber("FullChargeCapacity") ?? raw.pwNumber("AppleRawMaxCapacity"), "mAh")),
            ("标称充电容量", pwFormat(b.pwNumber("NominalChargeCapacity"), "mAh")),
            ("剩余容量", pwFormat(b.pwNumber("RemainingCapacity") ?? raw.pwNumber("AppleRawCurrentCapacity"), "mAh")),
            ("电池电压", pwFormat(raw.pwNumber("Voltage"), "V", scale: 1000)),
            ("电池电流", pwFormat(raw.pwNumber("InstantAmperage") ?? raw.pwNumber("Amperage"), "A", scale: 1000)),
            ("电池功率", pwFormat(batteryPower(raw))),
            ("方向", "正值表示充电，负值表示放电。")
        ]))
    ]
    let t = raw.pwDict("PowerTelemetryData")
    if !t.isEmpty {
        let date = raw.pwNumber("UpdateTime").map { DateFormatter.localizedString(from: Date(timeIntervalSince1970: $0), dateStyle: .medium, timeStyle: .medium) }
        groups.append(HWGroup("AppleSmartBattery · 最近一次遥测", pwFields([
            ("系统更新时间", date),
            ("整机负载 · SystemLoad", pwFormat(t.pwWatts("SystemLoad"))),
            ("直流输入 · SystemPowerIn", pwFormat(t.pwWatts("SystemPowerIn"))),
            ("输入电压", pwFormat(t.pwNumber("SystemVoltageIn"), "V", scale: 1000)),
            ("输入电流", pwFormat(t.pwNumber("SystemCurrentIn"), "A", scale: 1000)),
            ("遥测错误计数", t.pwText("PowerTelemetryErrorCount")),
            ("采样说明", "由系统定期更新。查看秒级采样与平均值，请打开“实时功耗”。")
        ])))
    }
    return HWNode("内置电池", subtitle: status, icon: "battery.100percent", badge: percent, groups: groups)
}

private func powerAdapterNode(_ raw: PowerDict) -> HWNode {
    let a = raw.pwDict("AdapterDetails")
    let distribution = raw.pwDict("PowerDistribution")
    let watts = pwFormat(a.pwNumber("Watts"))
    let summary = pwFields([
        ("名称", a.pwText("Name") ?? a.pwText("Description")),
        ("厂商", a.pwText("Manufacturer")), ("型号", a.pwText("Model")),
        ("macOS 识别功率", watts),
        ("适配器电压", pwFormat(a.pwNumber("AdapterVoltage"), "V", scale: 1000)),
        ("适配器电流", pwFormat(a.pwNumber("Current"), "A", scale: 1000)),
        ("系统输入功率配置", pwFormat(distribution.pwWatts("IPDInputPower"))),
        ("输入电流配置", pwFormat(distribution.pwNumber("IPDInputCurrent"), "A", scale: 1000)),
        ("固件版本", a.pwText("FwVersion")), ("硬件版本", a.pwText("HwVersion")),
        ("序列号", a.pwText("SerialString")),
        ("说明", "macOS 识别功率与电源声明的供电档位可能不同。实际直流输入随负载、充电状态变化。")
    ])
    var groups = [HWGroup("适配器与输入配置", summary)]
    let selected = a.pwNumber("UsbHvcHvcIndex")
    let menu = a.pwList("UsbHvcMenu").enumerated().compactMap { index, item -> HWField? in
        guard let v = item.pwNumber("MaxVoltage"), let i = item.pwNumber("MaxCurrent"),
              let volts = pwFormat(v, "V", scale: 1000), let amps = pwFormat(i, "A", scale: 1000),
              let watt = pwFormat(v * i, scale: 1_000_000) else { return nil }
        let active = selected != nil && selected == item.pwNumber("Index")
        return HWField("档位 \(index + 1)" + (active ? " · 已选" : ""), "\(volts) × \(amps)  ·  \(watt)")
    }
    if !menu.isEmpty { groups.append(HWGroup("USB Power Delivery · 电源声明的供电档位", menu)) }
    return HWNode("外接电源", subtitle: a.pwText("Name") ?? a.pwText("Description") ?? "电源适配器",
                  icon: "powerplug", badge: watts ?? "", groups: groups)
}

private func powerPortNodes(_ raw: PowerDict) -> [HWNode] {
    let controllers = raw.pwList("PortControllerInfo")
    let fed = raw.pwList("FedDetails")
    return (0..<max(controllers.count, fed.count)).map { i in
        let c = i < controllers.count ? controllers[i] : [:]
        let f = i < fed.count ? fed[i] : [:]
        let maxPower = (f.pwWatts("FedMaxPower") ?? c.pwWatts("PortControllerMaxPower")).flatMap { $0 > 0 ? pwFormat($0) : nil }
        let connected = f.pwBool("FedExternalConnected").map { $0 ? "检测到外部连接" : "未检测到外部连接" }
        let fields = pwFields([
            ("注册表索引", String(i)), ("外部连接", connected),
            ("供电能力上限", maxPower),
            ("最大电压", f.pwNumber("FedMaxVoltage").flatMap { $0 > 0 ? pwFormat($0, "V", scale: 1000) : nil }),
            ("最大电流", f.pwNumber("FedMaxCurrent").flatMap { $0 > 0 ? pwFormat($0, "A", scale: 1000) : nil }),
            ("厂商 ID · VID", pwHex(f.pwNumber("FedVendorID"))),
            ("产品 ID · PID", pwHex(f.pwNumber("FedProductID"))),
            ("PD 规范修订码", f.pwText("FedPdSpecRevision")),
            ("控制器固件码", pwHex(c.pwNumber("PortControllerFwVersion"))),
            ("供电对象数量 · PDO", c.pwText("PortControllerNPDOs")),
            ("扩展功率对象数量", c.pwText("PortControllerNEprPDOs")),
            ("请求对象 · RDO", pwHex(c.pwNumber("PortControllerActiveContractRdo"))),
            ("控制器电源状态码", c.pwText("PortControllerPowerState")),
            ("端口说明", "按系统电源控制器数组编号，无法据此推断机身方位或雷电总线编号。")
        ])
        return HWNode("供电控制器 \(i + 1)", subtitle: connected ?? "Power Delivery", icon: "bolt.circle",
                      badge: maxPower ?? "", groups: [HWGroup("PortControllerInfo · FedDetails", fields)])
    }
}

func collectPower() -> [HWNode] {
    let reports = profiler("SPPowerDataType", timeout: 10)
    let raw = powerRegistry()
    let smc = PowerSMC()
    var nodes: [HWNode] = []
    let hasPack = raw.pwBool("BatteryInstalled") == true
    if hasPack {
        let battery = reports.first { $0.pwText("_name") == "spbattery_information" } ?? [:]
        nodes.append(powerBatteryNode(raw, battery, smc))
    }
    if !raw.pwDict("AdapterDetails").isEmpty { nodes.append(powerAdapterNode(raw)) }
    let ports = powerPortNodes(raw)
    let outputs = raw.pwList("PowerOutDetails")
    if !ports.isEmpty || !outputs.isEmpty {
        var groups = [HWGroup("控制器列表", ports.map { HWField($0.title, $0.subtitle + ($0.badge.isEmpty ? "" : " · " + $0.badge)) })]
        if outputs.isEmpty {
            groups.append(HWGroup("对外供电", [HWField("端口功率", "本次扫描未收到 PowerOutDetails。无法据此确定各外设的实际耗电量。")]))
        } else {
            for output in outputs {
                let port = output.pwText("PortIndex").map { " · 端口索引 " + $0 } ?? ""
                let fields = pwFields([
                    ("输出功率", pwFormat(output.pwWatts("Watts"))),
                    ("输出电压", pwFormat(output.pwNumber("AdapterVoltage"), "V", scale: 1000)),
                    ("输出电流", pwFormat(output.pwNumber("Current"), "A", scale: 1000))
                ])
                if !fields.isEmpty { groups.append(HWGroup("对外供电快照" + port, fields)) }
            }
        }
        nodes.append(HWNode("供电端口", subtitle: "USB Power Delivery", icon: "cable.connector",
                            badge: ports.isEmpty ? "" : "\(ports.count)", groups: groups.filter { !$0.fields.isEmpty },
                            children: ports))
    }
    if let smc {
        let temp = smc.float("TCMb", within: 5...125)
        let measured = pwFields([
            ("整机功率 · PSTR", pwFormat(smc.float("PSTR", within: 0.01...1500))),
            ("直流输入 · PDTR", hasPack ? pwFormat(smc.float("PDTR", within: 0.001...1500)) : nil),
            ("电池功率 · B0", hasPack ? pwFormat(smc.batteryWatts) : nil),
            ("芯片温度 · TCMb", temp.map { String(format: "%.1f °C", $0) }),
            ("电池温度 · TB0T", hasPack ? smc.float("TB0T", within: -10...100).map { String(format: "%.1f °C", $0) } : nil),
            ("说明", temp == nil ? nil : "不同型号的传感器位置可能不同。TCMb 是单个温度读数，不能代表所有核心。")
        ])
        var groups: [HWGroup] = measured.isEmpty ? [] : [HWGroup("传感器 · 扫描时快照", measured)]
        var fans = false
        for i in 0..<smc.fanCount {
            let fields = [("当前", "Ac"), ("目标", "Tg"), ("最小", "Mn"), ("最大", "Mx")].compactMap { label, suffix -> HWField? in
                let key = "F\(i)" + suffix
                guard let rpm = smc.float(key, within: 0...30_000) else { return nil }
                return HWField("\(label) · \(key)", String(format: "%.0f rpm", rpm))
            }
            if !fields.isEmpty { fans = true; groups.append(HWGroup("风扇 \(i+1)", fields)) }
        }
        if !groups.isEmpty {
            nodes.append(HWNode(fans ? "传感器与散热" : "传感器", subtitle: "AppleSMC",
                                icon: fans ? "fan" : "waveform.path.ecg", groups: groups))
        }
    }
    if let settings = reports.first(where: { $0.pwText("_name") == "sppower_information" }) {
        let groups = [("接入电源", "AC Power"), ("使用电池", "Battery Power")].compactMap { title, key -> HWGroup? in
            if key == "Battery Power", !hasPack { return nil }
            let d = settings.pwDict(key)
            let fields = [("低电量模式", "LowPowerMode"), ("高性能模式", "HighPowerMode"),
                          ("显示器休眠计时 · 分钟", "Display Sleep Timer"), ("磁盘休眠计时 · 分钟", "Disk Sleep Timer"),
                          ("系统休眠计时 · 分钟", "System Sleep Timer"), ("休眠模式代码", "Hibernate Mode"),
                          ("网络唤醒", "Wake On LAN")].compactMap { name, key -> HWField? in
                guard let v = d.pwText(key) else { return nil }
                return HWField(name, v == "Yes" ? "开启" : v == "No" ? "关闭" : v)
            }
            return fields.isEmpty ? nil : HWGroup(title, fields)
        }
        if !groups.isEmpty { nodes.append(HWNode("电源管理", subtitle: "系统配置快照", icon: "moon", groups: groups)) }
    }
    return nodes
}
