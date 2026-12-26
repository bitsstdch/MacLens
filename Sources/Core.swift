// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Darwin
import IOKit

// Read selected properties from the device tree. Never open a device or user client.
private final class CoreEntry {
    let object: io_registry_entry_t

    init?(_ path: String) {
        object = IORegistryEntryFromPath(mach_port_t(0), "IODeviceTree:" + path)
        if object == 0 { return nil }
    }
    private init(taking ref: io_registry_entry_t) { object = ref }
    deinit { if object != 0 { IOObjectRelease(object) } }
    subscript(_ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(object, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
    func text(_ key: String) -> String? { coreString(self[key]) }
    func number(_ key: String) -> Int? { coreInt(self[key]) }
    var name: String { text("name") ?? "" }
    var die: Int? { number("die-id") }
    var identifier: UInt64? {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(object, &id) == KERN_SUCCESS ? id : nil
    }
    func isDevice(_ type: String) -> Bool {
        if text("device_type") == type { return true }
        let label = name
        return label.hasPrefix(type) && label.dropFirst(type.count).allSatisfy { $0.isNumber }
    }
    func children(_ plane: String = kIODeviceTreePlane) -> [CoreEntry] {
        var it: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(object, plane, &it) == KERN_SUCCESS else { return [] }
        return Self.entries(it)
    }
    static func services(_ type: String) -> [CoreEntry] {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(mach_port_t(0), IOServiceMatching(type), &it) == KERN_SUCCESS else { return [] }
        return entries(it)
    }
    private static func entries(_ it: io_iterator_t) -> [CoreEntry] {
        defer { IOObjectRelease(it) }
        var result = [CoreEntry]()
        while true {
            let child = IOIteratorNext(it)
            guard child != 0 else { return result }
            result.append(CoreEntry(taking: child))
        }
    }
    var driver: CoreEntry? { children(kIOServicePlane).first { $0["CFBundleIdentifier"] != nil } }
}

private func coreString(_ value: Any?) -> String? {
    if let s = value as? String {
        let text = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
    if let n = value as? NSNumber { return n.stringValue }
    guard let data = value as? Data, !data.isEmpty else { return nil }
    let strings = data.split(separator: 0).compactMap { String(data: $0, encoding: .utf8) }
    guard !strings.isEmpty, !strings.contains(where: { $0.rangeOfCharacter(from: .controlCharacters) != nil }) else { return nil }
    return strings.joined(separator: " · ")
}

private func coreInt(_ value: Any?) -> Int? {
    if let n = value as? NSNumber { return n.intValue }
    if let s = value as? String { return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
    guard let data = value as? Data, (1...8).contains(data.count) else { return nil }
    let n = data.reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    return Int(exactly: n)
}

private func coreSys(_ key: String) -> Data? {
    var size = 0
    guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0, size <= 4096 else { return nil }
    var value = Data(count: size)
    let status = value.withUnsafeMutableBytes { sysctlbyname(key, $0.baseAddress, &size, nil, 0) }
    return status == 0 ? value.prefix(size) : nil
}
private func coreNum(_ key: String) -> Int? { coreInt(coreSys(key)) }
private func corePositive(_ n: Int?) -> Int? { n.flatMap { $0 > 0 ? $0 : nil } }
private func coreCount(_ key: String) -> Int? { corePositive(coreNum(key)) }
private func coreHex(_ n: Int) -> String { "0x" + String(n, radix: 16, uppercase: true) }
private func coreBytes(_ bytes: Int) -> String {
    for (unit, scale) in [("GiB", 1 << 30), ("MiB", 1 << 20), ("KiB", 1 << 10)] where bytes >= scale {
        if bytes % scale == 0 { return "\(bytes / scale) \(unit)" }
        return String(format: "%.2f %@", Double(bytes) / Double(scale), unit)
    }
    return "\(bytes) B"
}
private func coreGroup(_ title: String, _ fields: HWField?...) -> HWGroup {
    HWGroup(title, fields.compactMap { $0 })
}
private func coreField(_ name: String, _ value: String?, sensitive: Bool = false) -> HWField? {
    guard let value, !value.isEmpty else { return nil }
    return HWField(name, value, sensitive: sensitive)
}
private func coreNumber(_ name: String, _ n: Int?, suffix: String = "") -> HWField? {
    coreField(name, n.map { String($0) + suffix })
}
private func coreJoined(_ values: String?...) -> String {
    values.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
}

// Apple Silicon exports different tables on different SoCs. Match each domain by its
// name and ID from the same registry snapshot. Ignore unfamiliar record layouts.
private struct CoreClocks {
    let pmgr: CoreEntry?
    private var domains: [Int: String] = [:]
    private var clusters: [Int: Int] = [:]

    init(_ pmgr: CoreEntry?) {
        self.pmgr = pmgr
        guard let table = pmgr?["perf-domains"] as? Data, !table.isEmpty, table.count % 28 == 0 else { return }
        var conflicting = Set<Int>()
        for i in stride(from: 0, to: table.count, by: 28) {
            let raw = table[(i + 12)..<(i + 28)].prefix { $0 != 0 }
            let index = Int(table[i])
            guard let name = String(data: raw, encoding: .ascii), !name.isEmpty,
                  name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_-".contains($0)) }) else { continue }
            if domains[index] != nil { conflicting.insert(index) }
            domains[index] = name
        }
        for index in conflicting { domains[index] = nil }
        if let mapping = pmgr?["acc-clusters"] as? Data, mapping.count % 8 == 0 {
            for i in stride(from: 0, to: mapping.count, by: 8) {
                let id = Int(mapping[i + 1])
                guard clusters[id] == nil else { clusters.removeAll(); return }
                clusters[id] = Int(mapping[i])
            }
        }
    }

    // Tables consist of 32-bit little-endian frequency / voltage pairs. Some
    // processors expose a cycle time in the main table and kHz in the SRAM table.
    static func MHz(_ value: Any?, count: Int? = nil) -> [Int] {
        guard let data = value as? Data, data.count % 8 == 0, data.count <= 16384 else { return [] }
        let n = count ?? data.count / 8
        guard n <= data.count / 8 else { return [] }
        guard n > 1 else { return [] }
        var raw: [Int] = []
        for i in 0..<n {
            if let hz = coreInt(data.subdata(in: (8 * i)..<(8 * i + 4))), hz > 0 { raw.append(hz) }
        }
        guard raw.count > 1, raw == raw.sorted(), let peak = raw.last else { return [] }
        let divisor = peak >= 100_000_000 ? 1_000_000 : 1_000
        let values = raw.map { Int((Double($0) / Double(divisor)).rounded()) }
        guard values.allSatisfy({ (20...8500).contains($0) }), Set(values).count > 1 else { return [] }
        return Array(Set(values)).sorted()
    }

    static func fields(_ value: [Int], _ source: String) -> [HWField] {
        guard let min = value.first, let max = value.last else { return [] }
        return [
            HWField("固件频率范围", "\(min) – \(max) MHz"),
            HWField("频率档位（MHz）", value.map(String.init).joined(separator: " · ")),
            HWField("频率来源", "\(source) · 设备树档位，不代表当前频率")
        ]
    }

    func frequencyFields(cluster: Int? = nil, type: String) -> [HWField] {
        let domain: Int
        if let cluster, !type.isEmpty, let id = clusters[cluster], let name = domains[id], name.hasPrefix(type + "CPU") {
            domain = id
        } else if cluster == nil, domains.values.filter({ $0 == type }).count == 1,
                  let id = domains.first(where: { $0.value == type })?.key {
            domain = id
        } else { return [] }
        for suffix in ["-sram", ""] {
            let key = "voltage-states\(domain)" + suffix
            let table = Self.MHz(pmgr?[key])
            if !table.isEmpty { return Self.fields(table, (domains[domain] ?? type) + " / " + key) }
        }
        return []
    }
}

private func coreClockFor(_ entry: CoreEntry, _ clocks: [CoreClocks]) -> CoreClocks? {
    if let die = entry.die {
        let sameDie = clocks.filter { $0.pmgr?.die == die }
        if sameDie.count == 1 { return sameDie[0] }
    }
    guard clocks.count == 1, clocks[0].pmgr?.die == nil || entry.die == nil else { return nil }
    return clocks[0]
}

// A cluster ID can restart at zero on each die. Keep both dimensions even
// when the system also supplies a machine-wide logical cluster ID.
private struct CoreClusterKey: Hashable {
    let die: Int?
    let cluster: Int
}

private func coreCPU(_ chip: String, cpus: [CoreEntry], clocks: [CoreClocks]) -> HWNode {
    let cores = cpus.flatMap { $0.children() }.filter { $0.isDevice("cpu") }
    let count = coreCount("hw.physicalcpu") ?? coreCount("hw.physicalcpu_max")
    let logical = coreCount("hw.logicalcpu") ?? coreCount("hw.ncpu") ?? ProcessInfo.processInfo.processorCount
    let dies = Set(cores.compactMap { $0.die }).sorted()
    let indexed = cores.compactMap { cpu -> (CoreClusterKey, CoreEntry)? in
        guard let cluster = cpu.number("logical-cluster-id") ?? cpu.number("cluster-id") ?? cpu.number("die-cluster-id") else { return nil }
        return (CoreClusterKey(die: cpu.die, cluster: cluster), cpu)
    }
    let byCluster = Dictionary(grouping: indexed, by: { $0.0 }).mapValues { $0.map { $0.1 } }
    let reportedClusters = cpus.count == 1 ? corePositive(cpus[0].number("cpu-cluster-count")) : nil
    var groups = [coreGroup("处理器",
        HWField("芯片", chip),
        coreField("指令架构", coreString(coreSys("hw.machine")) ?? (coreNum("hw.optional.arm64") == 1 ? "arm64" : nil)),
        coreNumber("物理核心", count),
        coreNumber("逻辑处理器", logical),
        coreNumber("设备树 CPU 节点", corePositive(cores.count)),
        coreField("晶粒编号", dies.map(String.init).joined(separator: " · ")),
        coreNumber("处理器封装", coreCount("hw.packages")),
        coreNumber("核心簇", reportedClusters ?? corePositive(byCluster.count)),
        coreField("缓存行", coreCount("hw.cachelinesize").map(coreBytes)),
        coreField("CPU 家族编号", coreNum("hw.cpufamily").map(coreHex)),
        coreField("系统报告频率", coreCount("hw.cpufrequency").map { "\($0 / 1_000_000) MHz" }),
        coreField("系统报告的最高频率", coreCount("hw.cpufrequency_max").map { "\($0 / 1_000_000) MHz" }),
        coreField("计时时基", coreCount("hw.tbfrequency").map { "\($0) Hz" })
    )]
    var levelCount = min(coreCount("hw.nperflevels") ?? 0, 64)
    // Some releases expose the individual perflevel keys without nperflevels.
    if levelCount == 0 {
        while levelCount < 64 && (coreCount("hw.perflevel\(levelCount).physicalcpu") ??
                                 coreCount("hw.perflevel\(levelCount).physicalcpu_max")) != nil { levelCount += 1 }
    }
    var descriptions = [String]()
    var levels = [(String, Int, Int)]()
    for index in 0..<max(1, levelCount) {
        let prefix = levelCount > 0 ? "hw.perflevel\(index)." : "hw."
        let name = coreString(coreSys(prefix + "name")) ?? (levelCount > 0 ? "性能层级 \(index)" : "核心")
        let title = ["Super": "超级核心", "Performance": "性能核心", "Efficiency": "能效核心"][name] ?? name
        let size = coreCount(prefix + "physicalcpu") ?? coreCount(prefix + "physicalcpu_max")
        let l2 = coreCount(prefix + "l2cachesize")
        if let size, levelCount > 0 { descriptions.append("\(size) 个\(title)") }
        if levelCount > 0, let size, let l2 { levels.append((title, size, l2)) }
        groups.append(coreGroup(title + "与缓存",
            coreField("系统分组", levelCount > 0 ? "\(name) · perflevel\(index)" : nil),
            coreNumber("物理核心", size),
            coreNumber("逻辑处理器", coreCount(prefix + "logicalcpu") ?? coreCount(prefix + "logicalcpu_max")),
            coreField("L1 指令缓存", coreCount(prefix + "l1icachesize").map(coreBytes)),
            coreField("L1 数据缓存", coreCount(prefix + "l1dcachesize").map(coreBytes)),
            coreField("L2 缓存", l2.map(coreBytes)),
            coreNumber("每组 L2 共享核心数", coreCount(prefix + "cpusperl2")),
            coreField("L3 缓存", coreCount(prefix + "l3cachesize").map(coreBytes))
        ))
    }
    let features = ["neon", "arm64", "arm.FEAT_AES", "arm.FEAT_SHA1", "arm.FEAT_SHA256", "arm.FEAT_SHA3", "arm.FEAT_SHA512", "arm.FEAT_CRC32", "arm.FEAT_DotProd", "arm.FEAT_FP16", "arm.FEAT_BF16", "arm.FEAT_I8MM", "arm.FEAT_LSE", "arm.FEAT_LSE2", "arm.FEAT_SME", "arm.FEAT_SME2", "arm.FEAT_SVE", "arm.FEAT_SVE2", "sse4_2", "avx1_0", "avx2_0", "fma", "aes", "bmi1", "bmi2"]
    let supported = features.filter { coreNum("hw.optional." + $0) == 1 }.map { $0.replacingOccurrences(of: "arm.FEAT_", with: "") }
    groups.append(coreGroup("指令集与特性",
        coreField("系统公开的特性", supported.joined(separator: " · ")),
        coreField("处理器特性", coreString(coreSys("machdep.cpu.features"))),
        coreField("扩展特性", coreString(coreSys("machdep.cpu.leaf7_features")))
    ))
    var nodes: [HWNode] = []
    let ordered = byCluster.keys.sorted { ($0.die ?? -1, $0.cluster) < ($1.die ?? -1, $1.cluster) }
    for key in ordered {
        let id = key.cluster
        guard let members = byCluster[key], let head = members.first else { continue }
        let clusterTitle = (dies.count > 1 ? key.die.map { "晶粒 \($0) · " } ?? "" : "") + "核心簇 \(id)"
        let kind = head.text("cluster-type") ?? ""
        let l2 = corePositive(head.number("l2-cache-size"))
        let kindCount = cores.filter { $0.text("cluster-type") == kind }.count
        let matching = levels.filter { !kind.isEmpty && $0.1 == kindCount && $0.2 == l2 }
        let title = matching.count == 1 ? matching[0].0 : (kind.isEmpty ? "核心" : "\(kind) 类核心")
        let ids = members.compactMap { $0.number("logical-cpu-id") ?? $0.number("cpu-id") }.sorted().map(String.init)
        let clock = coreClockFor(head, clocks)
        let cluster = clock?.pmgr?.die == nil ? head.number("cluster-id") : (head.number("die-cluster-id") ?? head.number("cluster-id"))
        let ambiguous = dies.count > 1 && clock?.pmgr?.die == nil && byCluster.values.filter { $0.first?.number("cluster-id") == cluster }.count > 1
        let fields = (ambiguous || cluster == nil) ? [] : (clock?.frequencyFields(cluster: cluster, type: kind) ?? [])
        let info = coreGroup("核心簇拓扑",
            coreNumber("逻辑簇编号", head.number("logical-cluster-id")),
            coreNumber("簇编号", head.number("cluster-id")),
            coreNumber("晶粒内簇编号", head.number("die-cluster-id")),
            coreField("设备树簇类型", kind),
            coreNumber("晶粒编号", head.number("die-id")),
            coreField("逻辑 CPU 编号", ids.joined(separator: " · ")),
            coreField("内核兼容标识", head.text("compatible")),
            coreField("簇内 L2 缓存", l2.map(coreBytes))
        )
        let speed = fields.first?.value
        nodes.append(HWNode(clusterTitle + " · " + title, subtitle: coreJoined(head.text("compatible")?.components(separatedBy: " · ").first, speed),
                            icon: "cpu", badge: "\(members.count) 核",
                            groups: [info, HWGroup("动态频率档位", fields)].filter { !$0.fields.isEmpty }))
        groups[0].fields.append(HWField(clusterTitle, coreJoined("\(members.count) 个\(title)", speed.map { "固件档位 " + $0 })))
    }
    if descriptions.isEmpty {
        let kinds = Dictionary(grouping: cores.compactMap { $0.text("cluster-type") }, by: { $0 })
        descriptions = kinds.keys.sorted().compactMap { kind in kinds[kind].map { "\($0.count) 个 \(kind) 类核心" } }
    }
    let badge = count.map { "\($0) 核" } ?? "\(logical) 线程"
    return HWNode("中央处理器 CPU", subtitle: descriptions.isEmpty ? chip : descriptions.joined(separator: " · "),
                  icon: "cpu", badge: badge,
                  groups: groups.filter { !$0.fields.isEmpty }, children: nodes)
}

private func coreMemorySnapshot() -> HWGroup {
    var data = vm_statistics64()
    var size = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    let result = withUnsafeMutablePointer(to: &data) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
            host_statistics64(host, HOST_VM_INFO64, $0, &size)
        }
    }
    var fields: [HWField] = []
    var pageSize: vm_size_t = 0
    if result == KERN_SUCCESS, host_page_size(host, &pageSize) == KERN_SUCCESS, pageSize > 0 {
        let names = ["活跃页", "非活跃页", "不可分页内存（Wired）", "空闲页", "压缩器占用", "可清除页", "文件支持的页"]
        let counters = [data.active_count, data.inactive_count, data.wire_count, data.free_count, data.compressor_page_count, data.purgeable_count, data.external_page_count]
        for (label, pages) in zip(names, counters) {
            fields.append(HWField(label, coreBytes(Int(pages) * Int(pageSize))))
        }
    }
    var swap = xsw_usage()
    var bytes = MemoryLayout<xsw_usage>.size
    if sysctlbyname("vm.swapusage", &swap, &bytes, nil, 0) == 0 {
        fields.append(HWField("交换空间已用 / 总计", coreBytes(Int(swap.xsu_used)) + " / " + coreBytes(Int(swap.xsu_total))))
    }
    return HWGroup("内存快照 · 各项可能重叠", fields)
}

private func coreMemory(_ banks: [[String: Any]], capacity: String, chosen: CoreEntry?, product: CoreEntry?, controllers: [CoreEntry]) -> HWNode {
    let modules = banks.flatMap { bank -> [[String: Any]] in
        if let items = bank["_items"] as? [[String: Any]], !items.isEmpty { return items }
        return banks.count > 1 ? [bank] : []
    }
    func values(_ key: String) -> String? {
        let result = Set((banks + modules).compactMap { coreString($0[key]) }).sorted()
        return result.isEmpty ? nil : result.joined(separator: " · ")
    }
    let type = values("dimm_type") ?? chosen?.text("dram-type")
    let brand = values("dimm_manufacturer") ?? chosen?.text("dram-vendor")
    let ramBytes = coreCount("hw.memsize") ?? Int(exactly: ProcessInfo.processInfo.physicalMemory)
    var groups = [coreGroup("物理内存",
        HWField("内存", capacity), coreField("类型", type), coreField("制造商", brand),
        coreField("内存速度", values("dimm_speed")),
        coreField("可升级", product?.number("upgradeable-memory").flatMap { [0:"否", 1:"是"][$0] }),
        coreField("总字节数", corePositive(ramBytes).map { "\($0) B" }),
        coreField("系统可用总量", coreCount("hw.memsize_usable").map(coreBytes)),
        coreField("内存页大小", coreCount("hw.pagesize").map(coreBytes)),
        coreField("DRAM 厂商编号", chosen?.number("dram-vendor-id").map(coreHex)),
        coreNumber("DRAM ECC 标志", chosen?.number("dram-ecc")),
        coreField("DRAM ECC 模式", chosen?.text("dram-ecc-mode"))
    )]
    for mcc in controllers {
        let driver = mcc.driver
        let suffix = controllers.count > 1 ? " · " + mcc.name : ""
        groups.append(coreGroup("内存与缓存控制器" + suffix,
        coreNumber("晶粒编号", mcc.die),
        coreField("兼容标识", mcc.text("compatible")),
        coreField("控制器驱动", driver?.text("IOClass")),
        coreField("驱动标识符", driver?.text("CFBundleIdentifier")),
        coreNumber("AMCC 数量字段", mcc.number("amcc-count")),
        coreField("AMCC 使能掩码", mcc.number("amcc-enable-mask").map(coreHex)),
        coreNumber("每个 AMCC 的 DCS 数量", mcc.number("dcs-count-per-amcc"))
        ))
    }
    for bank in modules {
        groups.append(coreGroup(coreString(bank["_name"]) ?? "内存插槽",
            coreField("容量", coreString(bank["dimm_size"])),
            coreField("类型", coreString(bank["dimm_type"])),
            coreField("速度", coreString(bank["dimm_speed"])),
            coreField("制造商", coreString(bank["dimm_manufacturer"])),
            coreField("料号", coreString(bank["dimm_part_number"])),
            coreField("序列号", coreString(bank["dimm_serial_number"]), sensitive: true)
        ))
    }
    groups.append(coreMemorySnapshot())
    return HWNode("内存", subtitle: coreJoined(brand, type), icon: "memorychip", badge: capacity, groups: groups.filter { !$0.fields.isEmpty })
}

private func coreGPU(_ records: [[String: Any]], devices: [CoreEntry], product: CoreEntry?) -> [HWNode] {
    var entries: [(CoreEntry?, CoreEntry?)] = []
    var seen = Set<UInt64>()
    for gpu in devices.filter({ $0.isDevice("sgx") || $0.isDevice("gpu") }) {
        let children = gpu.children(kIOServicePlane)
        let drivers = children.filter { $0["gpu-core-count"] != nil || $0["MetalPluginName"] != nil ||
            IOObjectConformsTo($0.object, "IOAccelerator") != 0 }
        if drivers.isEmpty { entries.append((gpu, nil)) }
        for driver in drivers {
            if let id = driver.identifier, !seen.insert(id).inserted { continue }
            entries.append((gpu, driver))
        }
    }
    for driver in CoreEntry.services("IOAccelerator") {
        guard let id = driver.identifier, seen.insert(id).inserted else { continue }
        entries.append((nil, driver))
    }
    func node(_ gpu: [String: Any], _ device: CoreEntry?, _ current: CoreEntry?) -> HWNode {
        let model = coreString(gpu["sppci_model"]) ?? coreString(gpu["_name"]) ?? current?.text("model") ?? device?.name ?? "GPU"
        let config = current?["GPUConfigurationVariable"] as? [String: Any] ?? [:]
        let hardwareCount = current?.number("gpu-core-count") ?? device?.number("gpu-core-count") ?? coreInt(config["num_cores"])
        let profileCount = corePositive(coreInt(gpu["sppci_cores"]))
        let cores = profileCount ?? corePositive(hardwareCount)
        let stats = current?["PerformanceStatistics"] as? [String: Any] ?? [:]
        let table = CoreClocks.MHz(device?["perf-states"], count: device?.number("perf-state-count"))
        let metal = coreString(gpu["spdisplays_metal"]) ?? coreString(gpu["spdisplays_metal_family"])
        let groups = [
            coreGroup("图形处理器",
                HWField("芯片型号", model),
                coreNumber("核心数", cores),
                coreNumber("驱动核心数字段", hardwareCount != cores ? hardwareCount : nil),
                coreField("设备树名称", device?.name),
                coreNumber("晶粒编号", device?.die),
                coreField("兼容标识", device?.text("compatible")),
                coreField("厂商编号", current?.number("vendor-id").map(coreHex)),
                coreField("总线", (gpu["sppci_bus"] as? String) == "spdisplays_builtin" ? "内建" : coreString(gpu["sppci_bus"])),
                coreField("Metal 支持", metal == "spdisplays_supported" ? "支持" : metal),
                coreField("图形特性集", device != nil ? product?.text("graphics-featureset-class") : nil),
                coreField("显存", coreString(gpu["spdisplays_vram"]) ?? coreString(gpu["spdisplays_vram_shared"])),
                coreField("GPU 代号", coreString(config["gpu_gen"])),
                coreField("GPU 变体", coreString(config["gpu_var"])),
                coreField("mGPU 数量", coreString(config["num_mgpus"])),
                coreField("USC 代号", coreString(config["usc_gen"]))
            ),
            HWGroup("动态频率档位", CoreClocks.fields(table, (device?.name ?? "GPU") + " / perf-states")),
            coreGroup("驱动与 Metal",
                coreField("驱动类", current?.text("IOClass")),
                coreField("驱动标识符", current?.text("CFBundleIdentifier")),
                coreField("源码版本", current?.text("IOSourceVersion")),
                coreField("Metal 插件", current?.text("MetalPluginName")),
                coreField("Metal 设备类", current?.text("MetalPluginClassName")),
                coreField("AGX 跟踪版本", current?.text("AGXTraceCodeVersion"))
            ),
            coreGroup("驱动统计快照",
                coreNumber("GPU 使用率", coreInt(stats["Device Utilization %"]), suffix: " %"),
                coreNumber("渲染器使用率", coreInt(stats["Renderer Utilization %"]), suffix: " %"),
                coreNumber("分块器使用率", coreInt(stats["Tiler Utilization %"]), suffix: " %"),
                coreField("在用系统内存", coreInt(stats["In use system memory"]).map(coreBytes)),
                coreField("已分配系统内存", coreInt(stats["Alloc system memory"]).map(coreBytes))
            )
        ]
        return HWNode("图形处理器 GPU", subtitle: coreJoined(model, table.last.map { "最高档 \($0) MHz" }),
                      icon: "square.3.layers.3d", badge: cores.map { "\($0) 核" } ?? "", groups: groups.filter { !$0.fields.isEmpty })
    }
    guard !records.isEmpty || !entries.isEmpty else { return [] }
    let model = coreString(records.first?["sppci_model"])
    let registryModel = entries.first?.1?.text("model")
    if records.count <= 1 && entries.count <= 1 &&
       (model == nil || registryModel == nil || model == registryModel) {
        return [node(records.first ?? [:], entries.first?.0, entries.first?.1)]
    }
    // One logical GPU may span several hardware entries. Keep the two views
    // separate whenever there is no one-to-one mapping between them.
    var children: [HWNode] = []
    for (i, record) in records.enumerated() {
        var item = node(record, nil, nil)
        item.title = "GPU · 系统报告 \(i + 1)"
        children.append(item)
    }
    for (i, pair) in entries.enumerated() {
        var item = node([:], pair.0, pair.1)
        item.title = "GPU · 注册表节点 \(i + 1)"
        children.append(item)
    }
    let headline = records.count == 1 ? children.first?.badge ?? "" : ""
    return [HWNode("图形处理器 GPU", subtitle: "分来源列出", icon: "square.3.layers.3d", badge: headline,
        groups: [HWGroup("系统与设备树", [
            HWField("系统报告条目", String(records.count)), HWField("注册表节点", String(entries.count)),
            HWField("说明", "系统与注册表可能描述同一组硬件，核心数按各自来源显示。")
        ])], children: children)]
}

private func coreANE(_ entry: CoreEntry, clocks: CoreClocks?) -> HWNode {
    let driver = entry.children(kIOServicePlane).first { $0["DeviceProperties"] != nil } ?? entry.driver
    let properties = driver?["DeviceProperties"] as? [String: Any] ?? [:]
    func prop(_ key: String) -> String? { coreString(properties["ANEDeviceProperty" + key]) }
    let count = corePositive(coreInt(properties["ANEDevicePropertyNumANECores"])) ??
        corePositive(driver?.number("ane-core-count")) ?? corePositive(entry.number("ane-core-count"))
    let architecture = prop("TypeANEArchitectureTypeStr")
    let freq = clocks?.frequencyFields(type: "ANE") ?? []
    let groups = [
        coreGroup("Apple Neural Engine",
            coreNumber("核心数", count), coreField("架构标识", architecture),
            coreField("设备树名称", entry.name), coreNumber("晶粒编号", entry.die),
            coreNumber("ANE 编号", entry.number("ane-id")),
            coreField("硬件类型", entry.number("ane-type").map(coreHex)),
            coreField("硬件子类型", entry.number("ane-subtype").map(coreHex)),
            coreField("硬件版本字段", prop("ANEVersion")),
            coreField("次版本字段", prop("ANEMinorVersion")),
            coreField("兼容标识", entry.text("compatible"))
        ),
        HWGroup("动态频率档位", freq),
        coreGroup("固件和驱动",
            coreField("固件已加载", (driver?["FirmwareLoaded"] as? Bool).map { $0 ? "是" : "否" }),
            coreField("驱动类", driver?.text("IOClass")),
            coreField("驱动标识符", driver?.text("CFBundleIdentifier")),
            coreField("服务", entry.text("exclave-service"))
        )
    ]
    return HWNode("神经网络引擎 ANE", subtitle: coreJoined(architecture?.uppercased() ?? entry.name, freq.first.map { "固件档位 " + $0.value }),
                  icon: "brain", badge: count.map { "\($0) 核" } ?? "", groups: groups.filter { !$0.fields.isEmpty })
}

private func coreNeural(_ devices: [CoreEntry], _ clocks: [CoreClocks]) -> [HWNode] {
    let engines = devices.filter { $0.isDevice("ane") }
    guard !engines.isEmpty else { return [] }
    if engines.count == 1 { return [coreANE(engines[0], clocks: coreClockFor(engines[0], clocks))] }
    let children: [HWNode] = engines.enumerated().map { index, engine in
        let clock = coreClockFor(engine, clocks)
        let exact = engine.die != nil && clock?.pmgr?.die == engine.die
        var item = coreANE(engine, clocks: exact ? clock : nil)
        item.title = "ANE · \(engine.name) · 节点 \(index + 1)"
        return item
    }
    let fields = children.map { HWField($0.title, coreJoined($0.badge, $0.subtitle)) }
    return [HWNode("神经网络引擎 ANE", subtitle: "按设备树列出", icon: "brain", badge: "\(children.count) 节点",
                   groups: [HWGroup("各节点单独报告的规格", fields)], children: children)]
}

// Keep low-level components searchable without putting each register bank in the
// main list. "compatible" contains driver matching strings, not retail chip names.
private func coreControllers(_ devices: [CoreEntry]) -> HWNode? {
    let titles = ["媒体与图像处理", "内置总线与器件", "显示与音频", "外设与高速接口", "管理与协处理器", "其他片上设备"]
    let names = ["avd":"视频解码", "ave":"视频编码", "apr":"ProRes", "isp":"图像信号处理", "jpeg":"JPEG", "scaler":"图像缩放",
                 "sep":"安全隔区", "aop":"常开处理器", "smc":"系统管理控制器", "pmgr":"电源管理", "dcp":"显示协处理器",
                 "pmp":"电源管理处理器", "ans":"存储控制器", "audio-control":"音频控制", "smctempsensor":"温度传感器"]
    var categories = [[HWGroup]](repeating: [], count: titles.count)
    func add(_ device: CoreEntry, to category: Int, on bus: String? = nil) {
        let type = device.text("device_type") ?? ""
        let driver = device.driver
        let title = coreJoined(names[type], [bus, device.name].compactMap { $0 }.joined(separator: " / "))
        let address: String?
        if bus != nil, let data = device["reg"] as? Data, data.count >= 4 {
            address = coreInt(data.prefix(4)).map(coreHex)
        } else { address = nil }
        let group = coreGroup(title,
            coreField("设备类型", type),
            coreNumber("晶粒编号", device.die),
            coreField("兼容标识", device.text("compatible")),
            coreField("总线地址字段", address),
            coreField("驱动类", driver?.text("IOClass")),
            coreField("驱动标识符", driver?.text("CFBundleIdentifier")),
            coreField("驱动源码版本", driver?.text("IOSourceVersion")),
            coreField("固件版本", driver?.text("FirmwareVersion") ?? driver?.text("ISPFirmwareVersion")),
            coreField("注册表 ID", device.identifier.map { "0x" + String($0, radix: 16) })
        )
        if !title.isEmpty && !group.fields.isEmpty { categories[category].append(group) }
    }
    for device in devices {
        guard let type = device.text("device_type"), !type.hasSuffix("error-handler") else { continue }
        if ["ane", "sgx", "mcc"].contains(type) { continue }
        if ["isp","avd","ave","apr","jpeg","scaler","gfx-asc"].contains(type) {
            add(device, to: 0)
        } else if ["i2c","spi","qspi","uart"].contains(type) {
            add(device, to: 1)
            for child in device.children() { add(child, to: 1, on: device.name) }
        } else if ["disp","ext-display","dcp","dp-","AAPL,","admac","iis-","iop-audio","iop-voice"].contains(where: type.hasPrefix) {
            add(device, to: 2)
        } else if ["acio","atc","auss","bluetooth","centauri","pci","apcie","usb","ans","dockchannel","mtp"].contains(where: type.hasPrefix) {
            add(device, to: 3)
        } else if ["pmgr","pmp","smc","sep","aop","aop2","aes","sio","smctempsensor","wdt","timer"].contains(type) {
            add(device, to: 4)
        } else if type != "dart" && type != "interrupt-controller" {
            add(device, to: 5)
        }
    }
    var summary: [HWField] = []
    var children: [HWNode] = []
    let symbols = ["film", "memorychip", "display", "cable.connector", "cpu", "square.grid.3x3"]
    for (i, list) in categories.enumerated() where !list.isEmpty {
        let count = "\(list.count) 项"
        children.append(HWNode(titles[i], subtitle: "IODeviceTree / arm-io", icon: symbols[i], badge: count, groups: list))
        summary.append(HWField(titles[i], count))
    }
    guard !children.isEmpty else { return nil }
    summary.append(HWField("读数说明", "按设备树节点统计。兼容标识用于驱动匹配，可能包含其他兼容型号。"))
    return HWNode("片上控制器与器件", subtitle: "媒体引擎 · I²C · SPI · 协处理器", icon: "cpu",
                  groups: [HWGroup("设备树分类", summary)], children: children)
}

func collectCore() -> [HWNode] {
    let tree = CoreEntry("/")
    let chosen = CoreEntry("/chosen")
    let product = CoreEntry("/product")
    let roots = tree?.children() ?? []
    let arms = roots.filter { $0.isDevice("arm-io") }
    let arm = arms.first ?? CoreEntry("/arm-io")
    let devices = arms.isEmpty ? (arm?.children() ?? []) : arms.flatMap { $0.children() }
    let clocks = devices.filter { $0.isDevice("pmgr") }.map { CoreClocks($0) }
    // SPHardwareDataType may block while it queries Activation Lock. On Apple
    // Silicon the device tree already exposes the identifiers and boot stages.
    let types = ["SPSoftwareDataType", "SPMemoryDataType", "SPDisplaysDataType"]
    var profile: [String: [[String: Any]]] = [:]
    if let data = runCommand("/usr/sbin/system_profiler", ["-json", "-detailLevel", "mini"] + types, timeout: 8),
       let sections = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        for key in types { profile[key] = sections[key] as? [[String: Any]] }
    }
    let needsHardware = product?.text("product-name") == nil || product?.text("product-soc-name") == nil
    let hw = needsHardware ? (profiler("SPHardwareDataType", timeout: 12).first ?? [:]) : [:]
    let os = profile["SPSoftwareDataType"]?.first ?? [:]
    let model = coreString(hw["machine_model"]) ?? tree?.text("model") ?? coreString(coreSys("hw.model")) ?? "未报告"
    let name = coreString(hw["machine_name"]) ?? product?.text("product-name")?.components(separatedBy: " (").first ?? "Mac"
    let chip = coreString(hw["chip_type"]) ?? product?.text("product-soc-name") ?? coreString(coreSys("machdep.cpu.brand_string")) ?? "未报告"
    let banks = profile["SPMemoryDataType"] ?? []
    let total = banks.count == 1 ? coreString(banks.first?["SPMemoryDataType"]) : nil
    let bytes = coreCount("hw.memsize") ?? corePositive(Int(exactly: ProcessInfo.processInfo.physicalMemory))
    let memory = coreString(hw["physical_memory"]) ?? total ?? bytes.map(coreBytes) ?? "未报告"
    let version = ProcessInfo.processInfo.operatingSystemVersion
    let system = coreString(os["os_version"]) ?? "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    let modelPart = tree?.text("model-number").map { part -> String in
        guard let region = tree?.text("region-info"), !part.hasSuffix(region), !part.contains("/") else { return part }
        return part + region
    }
    let cpuTrees = roots.filter { $0.isDevice("cpus") }
    let cpu = coreCPU(chip, cpus: cpuTrees.isEmpty ? [CoreEntry("/cpus")].compactMap { $0 } : cpuTrees, clocks: clocks)
    let gpus = coreGPU(profile["SPDisplaysDataType"] ?? [], devices: devices, product: product)
    let neural = coreNeural(devices, clocks)
    let ram = coreMemory(banks, capacity: memory, chosen: chosen, product: product, controllers: devices.filter { $0.isDevice("mcc") })
    let groups = [
        coreGroup("整机配置",
            HWField("芯片", chip), HWField("内存", memory),
            HWField("系统版本", system), HWField("机型标识符", model),
            coreField("机型全称", product?.text("product-name")),
            coreField("型号号码", coreString(hw["model_number"]) ?? modelPart),
            coreField("监管型号", tree?.text("regulatory-model-number")),
            coreField("中央处理器", coreJoined(cpu.badge, cpu.subtitle)),
            coreField("图形处理器", gpus.map { coreJoined($0.subtitle, $0.badge) }.joined(separator: "、")),
            coreField("神经网络引擎", neural.map { coreJoined($0.badge, $0.subtitle) }.joined(separator: "、"))
        ),
        coreGroup("芯片与平台",
            coreField("平台代号", tree?.text("platform-name")),
            coreField("SoC 代际", arm?.text("soc-generation")),
            coreField("芯片编号", chosen?.number("chip-id").map(coreHex)),
            coreField("芯片修订号", arm?.number("chip-revision").map(coreHex)),
            coreField("主板编号", chosen?.number("board-id").map(coreHex)),
            coreField("硬件目标", tree?.text("target-type")),
            coreField("硬件子型号", tree?.text("target-sub-type")),
            coreField("无线芯片标识", product?.text("wifi-chipset")),
            coreField("平台驱动", arm?.driver?.text("CFBundleIdentifier"))
        ),
        coreGroup("系统与固件",
            coreField("内核版本", coreString(os["kernel_version"]) ?? coreString(coreSys("kern.osrelease"))),
            coreField("构建版本", coreString(coreSys("kern.osversion"))),
            coreField("系统固件版本", coreString(hw["boot_rom_version"]) ?? chosen?.text("system-firmware-version")),
            coreField("系统加载程序", coreString(hw["os_loader_version"])),
            coreField("第一阶段启动固件", chosen?.text("iboot-stage-one-tag")),
            coreField("第二阶段启动固件", chosen?.text("iboot-stage-two-tag") ?? chosen?.text("firmware-version")),
            coreField("SMC 版本", coreString(hw["SMC_version_system"])),
            coreField("硬件虚拟化", coreNum("kern.hv_support").map { $0 == 1 ? "支持" : "未报告支持" })
        ),
        coreGroup("制造与设备标识",
            coreField("制造商", tree?.text("manufacturer")),
            coreField("原产地代码", tree?.text("country-of-origin")),
            coreField("地区代码", tree?.text("region-info")),
            coreField("设备序列号", tree?.text("IOPlatformSerialNumber") ?? coreString(hw["serial_number"]), sensitive: true),
            coreField("硬件 UUID", tree?.text("IOPlatformUUID") ?? coreString(hw["platform_UUID"]), sensitive: true),
            coreField("主板序列号", tree?.text("mlb-serial-number"), sensitive: true)
        )
    ]
    let mac = HWNode(name, subtitle: coreJoined(chip, memory), icon: name.contains("Book") ? "laptopcomputer" : "desktopcomputer",
                     badge: model, groups: groups.filter { !$0.fields.isEmpty })
    var result = [mac, cpu] + gpus + neural + [ram]
    if let controllers = coreControllers(devices) { result.append(controllers) }
    return result
}
