// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Darwin
import IOKit
import Metal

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

func coreString(_ value: Any?) -> String? {
    if let s = value as? String {
        let text = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
    if let n = value as? NSNumber { return n.stringValue }
    guard let data = value as? Data, !data.isEmpty else { return nil }
    let parts = data.split(separator: 0)
    let strings = parts.compactMap { String(data: $0, encoding: .utf8) }
    guard parts.count == strings.count else { return nil }
    guard !strings.isEmpty, !strings.contains(where: { $0.rangeOfCharacter(from: .controlCharacters) != nil }) else { return nil }
    return strings.joined(separator: " · ")
}

func coreInt(_ value: Any?) -> Int? {
    if let n = value as? NSNumber {
        guard CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return Int(n.stringValue) ?? Int(exactly:n.doubleValue)
    }
    if let s = value as? String {
        let text = s.trimmingCharacters(in:.whitespacesAndNewlines)
        return text.lowercased().hasPrefix("0x") ? Int(text.dropFirst(2),radix:16) : Int(text)
    }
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
func corePositive(_ n: Int?) -> Int? { n.flatMap { $0 > 0 ? $0 : nil } }
private func coreCount(_ key: String) -> Int? { corePositive(coreNum(key)) }
private func coreHex(_ n: Int) -> String { "0x" + String(n, radix: 16, uppercase: true) }
func coreBytes(_ bytes: Int) -> String {
    for (unit, scale) in [("GiB", 1 << 30), ("MiB", 1 << 20), ("KiB", 1 << 10)] where bytes >= scale {
        if bytes % scale == 0 { return "\(bytes / scale) \(unit)" }
        return String(format: "%.2f %@", Double(bytes) / Double(scale), unit)
    }
    return "\(bytes) B"
}
func coreGroup(_ title: String, _ fields: HWField?...) -> HWGroup {
    HWGroup(title, fields.compactMap { $0 })
}
func coreField(_ name: String, _ value: String?, sensitive: Bool = false) -> HWField? {
    guard let value, !value.isEmpty else { return nil }
    return HWField(name, value, sensitive: sensitive)
}
func coreNumber(_ name: String, _ n: Int?, suffix: String = "") -> HWField? {
    coreField(name, n.map { String($0) + suffix })
}
func coreJoined(_ values: String?...) -> String {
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
        if let cluster, !type.isEmpty, let id = clusters[cluster], let name = domains[id], name.hasPrefix(type + "CPU"),
           name.dropFirst(type.count + 3).allSatisfy({ $0.isASCII && $0.isNumber }) {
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

private func coreCPU(_ chip: String, cpus: [CoreEntry], clocks: [CoreClocks]) -> HWNode {
    var seen = Set<UInt64>()
    func cpuChildren(_ root: CoreEntry, die: Int? = nil, depth: Int = 0) -> [CPUCore] {
        guard depth < 4 else { return [] }
        let inherited = root.die ?? die
        return root.children().flatMap { entry -> [CPUCore] in
            if let id = entry.identifier, !seen.insert(id).inserted { return [] }
            guard entry.isDevice("cpu") else { return cpuChildren(entry,die:inherited,depth:depth+1) }
            return [CPUCore { key in
                if key == "die-id" { return entry.die ?? inherited }
                return entry[key]
            }]
        }
    }
    let records = cpus.flatMap { cpuChildren($0) }
    let reported = cpus.count == 1 ? cpus[0].number("cpu-cluster-count") : nil
    let profile = CPUProfile(records, reported:reported, multipleRoots:cpus.count > 1, read:coreSys)
    let roles = profile.roles
    let dies = Set(profile.cores.compactMap(\.die)).sorted()
    let total = profile.count
    let family = CPUFamily.name(profile.family)
    let labels = profile.breakdown
    let coreNames = profile.coreNames
    let subfamily = coreNum("hw.cpusubfamily")
    let completeClusters = profile.clusters.allSatisfy { $0.id != nil }
    let knownClusters = completeClusters ? corePositive(profile.clusters.count) : nil
    var primary = coreGroup("处理器",
        HWField("芯片型号", chip),
        coreField("CPU 家族代号", family),
        coreField("核心配置", labels ?? coreNames),
        coreField("核心代号与数量",labels == nil ? nil : coreNames),
        coreNumber("物理核心", total),
        coreNumber("当前可用物理核心", profile.available == total ? nil : profile.available),
        coreNumber("逻辑处理器", profile.threads),
        coreNumber("核心簇", profile.reportedClusters ?? knownClusters),
        coreField("晶粒编号", dies.map(String.init).joined(separator:" · ")),
        coreField("指令架构", coreString(coreSys("hw.machine")) ?? (coreNum("hw.optional.arm64") == 1 ? "arm64" : nil)),
        coreNumber("处理器封装", coreCount("hw.packages")))
    var notes: [String] = []
    if !records.isEmpty && profile.cores.count != total { notes.append("设备树节点数与系统核心总数不同，按来源分别列出。") }
    if labels == nil && !profile.levels.isEmpty { notes.append("系统分组数据不完整或与总数不一致。") }
    if !profile.cores.isEmpty && roles.isEmpty { notes.append("无法唯一对应系统分组，保留原始簇类型。") }
    if !completeClusters { notes.append("缺少一致的簇编号，单独列出相关核心。") }
    if !notes.isEmpty { primary.fields.append(HWField("核对结果",notes.joined())) }
    let metadata = coreGroup("家族标识与系统参数",
        coreField("CPU 家族编号", profile.family.map { String(format:"0x%08X",UInt32(truncatingIfNeeded:$0)) }),
        coreField("家族标识", CPUFamily.symbol(profile.family).map { "CPUFAMILY_ARM_" + $0 }),
        coreNumber("子家族编号",subfamily),
        coreField("子家族标识",subfamily.flatMap { CPUFamily.subfamilies[$0] }.map { "CPUSUBFAMILY_ARM_" + $0 }),
        coreField("物理核心数来源",profile.countSource),
        coreField("CPU 类型",coreNum("hw.cputype").map(coreHex)),
        coreField("CPU 子类型",coreNum("hw.cpusubtype").map(coreHex)),
        coreNumber("设备树 CPU 节点", corePositive(records.count)),
        coreNumber("已禁用或故障节点", corePositive(profile.disabled)),
        coreNumber("已识别的核心簇", knownClusters),
        coreField("缓存行", coreCount("hw.cachelinesize").map(coreBytes)),
        coreField("系统报告频率", coreCount("hw.cpufrequency").map { "\($0 / 1_000_000) MHz" }),
        coreField("系统报告的最高频率", coreCount("hw.cpufrequency_max").map { "\($0 / 1_000_000) MHz" }),
        coreField("计时时基", coreCount("hw.tbfrequency").map { "\($0) Hz" }))
    let levels = profile.levels.isEmpty ? [CPUClass(-1,coreSys)] : profile.levels
    var groups = levels.map(\.info) + [metadata]
    let features = ["neon", "arm64", "arm.FEAT_AES", "arm.FEAT_SHA1", "arm.FEAT_SHA256", "arm.FEAT_SHA3", "arm.FEAT_SHA512", "arm.FEAT_CRC32", "arm.FEAT_DotProd", "arm.FEAT_FP16", "arm.FEAT_BF16", "arm.FEAT_I8MM", "arm.FEAT_LSE", "arm.FEAT_LSE2", "arm.FEAT_SME", "arm.FEAT_SME2", "arm.FEAT_SVE", "arm.FEAT_SVE2", "sse4_2", "avx1_0", "avx2_0", "fma", "aes", "bmi1", "bmi2"]
    let supported = features.filter { coreNum("hw.optional." + $0) == 1 }.map { $0.replacingOccurrences(of: "arm.FEAT_", with: "") }
    groups.append(coreGroup("指令集与特性",
        coreField("系统公开的特性", supported.joined(separator: " · ")),
        coreField("处理器特性", coreString(coreSys("machdep.cpu.features"))),
        coreField("扩展特性", coreString(coreSys("machdep.cpu.leaf7_features")))
    ))

    func clockFields(_ item: CPUCluster) -> [HWField] {
        guard profile.uniqueCPUs, item.id != nil, let kind = item.kind, !kind.isEmpty else { return [] }
        let candidates = clocks.filter { clock in
            if let die = clock.pmgr?.die { return die == item.die }
            return clocks.count == 1
        }
        guard candidates.count == 1, let chosen = candidates.first else { return [] }
        let die = chosen.pmgr?.die
        let path: KeyPath<CPUCore,Int?> = die != nil && item.common(\.localCluster) != nil ? \.localCluster : \.cluster
        guard let id = item.common(path) else { return [] }
        let peers = profile.clusters.filter { die == nil || $0.die == die }
        guard peers.filter({ $0.common(path) == id }).count == 1 else { return [] }
        return chosen.frequencyFields(cluster:id, type:kind)
    }

    func cpuNode(_ core: CPUCore, role: String?) -> HWNode {
        let number = core.number.map { "CPU \($0)" } ?? core.name ?? "CPU"
        let code = CPUFamily.coreName(profile.family,compatible:core.compatible)
        let data = coreGroup("单个核心",
            coreField("CPU 家族代号", family), coreField("系统分组", role), coreField("核心代号（家族与设备树匹配）",code),
            coreField("设备树节点",core.name),
            coreNumber("逻辑 CPU 编号",core.logical), coreNumber("CPU 编号",core.physical),
            coreNumber("晶粒编号",core.die), coreField("簇类型",core.kind),
            coreNumber("逻辑簇编号",core.logicalCluster), coreNumber("簇编号",core.cluster),
            coreNumber("晶粒内簇编号",core.localCluster), coreNumber("簇内核心编号",core.slot),
            coreNumber("L2 缓存编号",core.cacheID), coreField("L2 缓存",core.l2.map(coreBytes)),
            coreField("设备树启动状态",core.state), coreField("设备树 status", core.status),
            coreField("驱动匹配标识",core.compatible))
        return HWNode(number,subtitle:coreJoined(role ?? core.kind.map { "\($0) 类核心" },code),
                      icon:"cpu",groups:[data])
    }

    var nodes: [HWNode] = []
    for item in profile.clusters {
        let role = item.kind.flatMap { roles[$0] }
        let title = role ?? item.kind.map { "\($0) 类核心" } ?? "核心"
        let children = item.members.map { cpuNode($0, role:role) }
        guard let id = item.id else { nodes += children; continue }
        let clusterTitle = (dies.count > 1 ? item.die.map { "晶粒 \($0) · " } ?? "" : "") + "核心簇 \(id)"
        let compat = item.common(\.compatible)
        let code = CPUFamily.coreName(profile.family,compatible:compat)
        let info = coreGroup("核心簇拓扑",
            coreField("系统分组",role),
            coreField("分组依据",role == nil ? nil : "核心总数与 L2 缓存唯一匹配"),
            coreField("核心代号（家族与设备树匹配）",code),
            coreNumber("逻辑簇编号",item.common(\.logicalCluster)), coreNumber("簇编号",item.common(\.cluster)),
            coreNumber("晶粒内簇编号",item.common(\.localCluster)),
            coreField("设备树簇类型",item.kind),coreNumber("晶粒编号",item.die),
            coreField("逻辑 CPU 编号",item.ids), coreField("簇内 L2 缓存",item.l2.map(coreBytes)),
            coreField("驱动匹配标识",compat),
            coreField("标识说明",compat != nil && code == nil ? "系统可沿用早期驱动匹配名，当前核心代号未确认。" : nil))
        let fields = clockFields(item)
        let speed = fields.first?.value
        nodes.append(HWNode(clusterTitle + " · " + title,subtitle:coreJoined(code,speed),
            icon:"cpu",badge:"\(item.members.count) 核",
            groups:[info,HWGroup("固件频率档位",fields)].filter { !$0.fields.isEmpty },children:children))
        primary.fields.append(HWField(clusterTitle,coreJoined("\(item.members.count) 个\(title)",code,speed)))
    }
    let badge = total.map { "\($0) 核" } ?? profile.threads.map { "\($0) 线程" } ?? ""
    groups.insert(primary,at:0)
    return HWNode("中央处理器 CPU",subtitle:labels ?? coreNames ?? coreJoined(chip,family),icon:"cpu",badge:badge,
                  groups:groups.filter { !$0.fields.isEmpty },children:nodes)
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

// Device-tree DRAM IDs and SPD module IDs have different encodings. Keep
// both sources, including disagreements, and never infer a type from a SoC.
private struct CoreMemoryReport {
    typealias Record = [String: Any]
    let rows: [Record]
    let modules: [Record]
    let treeVendor: String?
    let treeType: String?
    let vendorID: Int?

    init(_ banks: [Record], vendor: Any?, type: Any?, id: Any?) {
        var all = [Record](), leaves = [Record]()
        func visit(_ row: Record, nested: Bool) {
            all.append(row)
            let children = row["_items"] as? [Record] ?? []
            if children.isEmpty && (nested || banks.count > 1 || row["dimm_size"] != nil ||
                                   row["dimm_part_number"] != nil || row["dimm_serial_number"] != nil) {
                leaves.append(row)
            }
            for child in children { visit(child, nested: true) }
        }
        for bank in banks { visit(bank, nested: false) }
        rows = all
        modules = leaves
        treeVendor = Self.words(vendor)
        treeType = Self.words(type)
        if let n = id as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
            vendorID = nil
        } else if let s = id as? String, s.lowercased().hasPrefix("0x") {
            vendorID = Int(s.dropFirst(2), radix:16)
        } else {
            vendorID = coreInt(id).flatMap { $0 >= 0 ? $0 : nil }
        }
    }

    // Only strings can supply a manufacturer or a technology name. A binary
    // enum in dram-type must not become a control character or a guessed type.
    static func words(_ value: Any?) -> String? {
        guard !(value is NSNumber), let s = coreString(value)?.trimmingCharacters(in:.whitespacesAndNewlines),
              !["", "unknown", "dimm_unknown", "dimm_empty", "not available", "n/a", "未报告", "未知", "—", "-"].contains(s.lowercased()),
              s.contains(where: { $0.isLetter }) else { return nil }
        return s
    }
    func values(_ key: String) -> [String] {
        var seen = Set<String>()
        return rows.flatMap { row -> [String] in
            guard let value = row[key] else { return [] }
            let raw = value as? [Any] ?? [value]
            return raw.compactMap(Self.words)
        }.filter { seen.insert($0.lowercased()).inserted }
    }
    // Only decode explicit, bank-prefixed SPD IDs in the DIMM manufacturer
    // field. Leave unrecognized and longer non-padding identifiers untouched.
    static func moduleVendor(_ value: String) -> String {
        guard value.lowercased().hasPrefix("0x"), value.count >= 6, value.count.isMultiple(of:2),
              value.dropFirst(6).allSatisfy({ $0 == "0" }),
              let code = Int(value.dropFirst(2).prefix(4), radix:16) else { return value }
        return [0x80CE:"Samsung", 0x80AD:"SK hynix", 0x802C:"Micron",
                0x0198:"Kingston", 0x02FE:"Elpida"][code] ?? value
    }
    var types: [String] { values("dimm_type") }
    var vendors: [String] { values("dimm_manufacturer") }
    var technology: String? { types.isEmpty ? treeType : types.joined(separator:" · ") }
    var fallbackVendor: String? {
        guard vendors.isEmpty, treeVendor == nil, let id = vendorID, let type = treeType ?? technology,
              type.uppercased().hasPrefix("LPDDR"), !type.contains("·") else { return nil }
        // LPDDR MR5 manufacturer identifiers. The device tree does not state
        // its encoding explicitly, so this is always labeled a candidate.
        return [1:"Samsung", 2:"Qimonda", 3:"Elpida", 4:"Etron", 5:"Nanya", 6:"SK hynix",
                7:"Mosel", 8:"Winbond", 9:"ESMT", 254:"Numonyx", 255:"Micron"][id]
    }
    var brand: String? {
        var seen = Set<String>()
        let names = vendors.map(Self.moduleVendor).filter { seen.insert($0.lowercased()).inserted }.filter { !$0.lowercased().hasPrefix("0x") }
        if !names.isEmpty { return names.joined(separator:" · ") }
        return treeVendor
    }
}

private func coreMemory(_ banks: [[String: Any]], capacity: String, chosen: CoreEntry?, product: CoreEntry?, controllers: [CoreEntry]) -> HWNode {
    let report = CoreMemoryReport(banks, vendor:chosen?["dram-vendor"], type:chosen?["dram-type"], id:chosen?["dram-vendor-id"])
    let ramBytes = coreCount("hw.memsize") ?? Int(exactly: ProcessInfo.processInfo.physicalMemory)
    var groups = [coreGroup("物理内存",
        HWField("内存", capacity),
        coreField("类型 · 系统报告", report.types.joined(separator:" · ")),
        coreField("制造商 · 系统报告", report.vendors.joined(separator:" · ")),
        coreField("内存速度 · 系统报告", report.values("dimm_speed").joined(separator:" · ")),
        coreField("类型 · 设备树", report.treeType),
        coreField("制造商 · 设备树", report.treeVendor),
        coreField("DRAM 厂商编号 · 设备树", report.vendorID.map(coreHex)),
        coreField("候选厂商 · 按 LPDDR MR5 推测", report.fallbackVendor),
        coreField("可升级", product?.number("upgradeable-memory").flatMap { [0:"否", 1:"是"][$0] }),
        coreField("总字节数", corePositive(ramBytes).map { "\($0) B" }),
        coreField("系统可用总量", coreCount("hw.memsize_usable").map(coreBytes)),
        coreField("内存页大小", coreCount("hw.pagesize").map(coreBytes)),
        coreNumber("DRAM ECC 标志", chosen?.number("dram-ecc")),
        coreField("DRAM ECC 模式", chosen?.text("dram-ecc-mode"))
    )]
    for (i,mcc) in controllers.enumerated() {
        let driver = mcc.driver
        let suffix = controllers.count > 1 ? " \(i + 1) · " + mcc.name : ""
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
    for (i,bank) in report.modules.enumerated() {
        let id = CoreMemoryReport.words(bank["dimm_manufacturer"])
        let name = id.map(CoreMemoryReport.moduleVendor)
        groups.append(coreGroup(coreString(bank["_name"]) ?? "内存记录 \(i + 1)",
            coreField("容量", coreString(bank["dimm_size"])),
            coreField("类型", coreString(bank["dimm_type"])),
            coreField("速度", coreString(bank["dimm_speed"])),
            coreField("制造商", id),
            coreField("SPD 厂商标识解码", id == name ? nil : name),
            coreField("料号", coreString(bank["dimm_part_number"])),
            coreField("序列号", coreString(bank["dimm_serial_number"]), sensitive: true)
        ))
    }
    groups.append(coreMemorySnapshot())
    return HWNode("内存", subtitle: coreJoined(report.brand, report.technology), icon: "memorychip", badge: capacity, groups: groups.filter { !$0.fields.isEmpty })
}

#if DIAGNOSTICS
func verifyMemoryProfiles() {
    typealias M = CoreMemoryReport
    let devices: [M.Record] = [["dimm_manufacturer":"0x80AD0000", "dimm_type":"LPDDR4X"],
                               ["dimm_manufacturer":"Micron", "dimm_type":"LPDDR5X"]]
    let mixed = M([["_items":[["_items":devices]]]],vendor:nil,type:nil,id:nil)
    precondition(mixed.modules.count == 2 && mixed.brand == "SK hynix · Micron")
    precondition(mixed.technology == "LPDDR4X · LPDDR5X" && mixed.fallbackVendor == nil)
    let tree = M([["dimm_manufacturer":"unknown"]],vendor:Data("Other Vendor\0".utf8),type:"LPDDR6",id:1)
    precondition(tree.brand == "Other Vendor" && tree.technology == "LPDDR6" && tree.fallbackVendor == nil)
    let unrecognized = M([],vendor:nil,type:"LPDDR5",id:0x72)
    precondition(unrecognized.brand == nil && unrecognized.vendorID == 0x72)
    precondition(M([],vendor:nil,type:"LPDDR5",id:Data([6,0,0,0])).fallbackVendor == "SK hynix")
    precondition(M([],vendor:nil,type:"LPDDR4X",id:"0x01").fallbackVendor == "Samsung")
    precondition(M([],vendor:nil,type:"DDR5",id:1).brand == nil && M([],vendor:nil,type:nil,id:1).brand == nil)
    precondition(M.moduleVendor("0x80CE") == "Samsung" && M.moduleVendor("0x802C") == "Micron")
    precondition(M.moduleVendor("0xABCD") == "0xABCD")
    precondition(M([["dimm_type":"LPDDR5X", "dimm_manufacturer":"NewCo"]],vendor:nil,type:"LPDDR4",id:1).brand == "NewCo")
    print("PASS memory: nested profiles, multiple vendors, typed IDs, unknown vendors")
}
#endif

// The model reported by macOS, AGX driver family, Metal device class,
// configuration variant and USC generation are independent identifiers.
private enum GPUFacts {
    typealias Map = [String: Any]

    static func unsigned(_ value: Any?) -> UInt64? {
        if let n = value as? NSNumber {
            guard CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            return UInt64(n.stringValue)
        }
        if let bytes = value as? Data, (1...8).contains(bytes.count) {
            return bytes.reversed().reduce(0) { ($0 << 8) | UInt64($1) }
        }
        guard let text = coreString(value)?.lowercased() else { return nil }
        if text.hasPrefix("0x") { return UInt64(text.dropFirst(2), radix:16) }
        return UInt64(text)
    }

    static func count(_ value: Any?) -> Int? {
        var input = value
        if let s = value as? String {
            let trimmed = s.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
            for suffix in [" cores", " core", "-core", "核", "核心"] where trimmed.hasSuffix(suffix) {
                input = String(trimmed.dropLast(suffix.count))
                break
            }
        }
        guard let n = unsigned(input), n > 0, n < UInt16.max else { return nil }
        return Int(n)
    }

    static func counts(_ report: Map, _ driver: Any?, _ tree: Any?, _ config: Map) -> [(String,Int)] {
        let fields: [(String,Any?)] = [
            ("系统报告 · sppci_cores", report["sppci_cores"]),
            ("系统报告 · spdisplays_cores", report["spdisplays_cores"]),
            ("IOAccelerator · gpu-core-count", driver),
            ("设备树 · gpu-core-count", tree),
            ("驱动配置 · num_cores", config["num_cores"])
        ]
        return fields.compactMap { source, raw in count(raw).map { (source, $0) } }
    }

    static func architectureCode(_ architecture: String?) -> String? {
        guard let raw = architecture?.lowercased(),
              raw.range(of: #"^applegpu_g[0-9]+[a-z0-9]*$"#,options:.regularExpression) != nil else { return nil }
        return String(raw.dropFirst("applegpu_".count)).uppercased()
    }
    static func runtimeName(_ device: MTLDevice?) -> String? {
        if #available(macOS 14, *) { return device?.architecture.name }
        return nil
    }
    static func metalDetails(_ device: MTLDevice?) -> HWGroup {
        guard let device else { return HWGroup("Metal",[]) }
        let architecture = runtimeName(device)
        // Use the Metal API family numbers directly, without mapping them
        // to marketing names or inferring hardware codenames from them.
        let apple: [String] = (1...11).compactMap { n in
            guard let family = MTLGPUFamily(rawValue: 1000 + n), device.supportsFamily(family) else { return nil }
            return "Apple \(n)"
        }
        return coreGroup("Metal · 运行时设备",
            HWField("Metal 型号", device.name),
            coreField("GPU 架构 · MTLArchitecture", architecture),
            HWField("Metal 注册表 ID", "0x" + String(device.registryID,radix:16,uppercase:true)),
            coreField("支持的 GPU 功能族", apple.joined(separator:" · ")),
            HWField("统一内存", device.hasUnifiedMemory ? "是" : "否"),
            coreNumber("最大线程组内存", corePositive(device.maxThreadgroupMemoryLength), suffix:" B"),
            coreField("建议工作集上限", Int(exactly:device.recommendedMaxWorkingSetSize).flatMap { corePositive($0) }.map(coreBytes)))
    }

    static func architecture(_ config: Map, metalClass: String?) -> HWGroup {
        let deviceCode = metalClass.flatMap { name -> String? in
            guard name.range(of: #"^AGXG[0-9]+[A-Za-z0-9]*Device$"#,options:.regularExpression) != nil else { return nil }
            return String(name.dropFirst(3).dropLast(6))
        }
        let raw = config["core_mask_list"] as? [Any] ?? []
        let masks = raw.compactMap(unsigned)
        let valid = masks.count == raw.count && !masks.isEmpty && !masks.contains(.max)
        let partitions = count(config["num_mgpus"])
        return coreGroup("GPU 架构与配置 · IORegistry",
            coreField("Metal 设备类标识", deviceCode),
            coreField("图形代际 · gpu_gen", coreString(config["gpu_gen"])),
            coreField("配置变体 · gpu_var", coreString(config["gpu_var"])),
            coreField("USC 代际 · usc_gen", coreString(config["usc_gen"])),
            coreNumber("mGPU 数量 · num_mgpus", partitions),
            coreField("各掩码置位数", valid ? masks.map { String($0.nonzeroBitCount) }.joined(separator:" + ") : nil),
            coreField("核心掩码 · core_mask_list", valid ? masks.map { "0x" + String($0,radix:16,uppercase:true) }.joined(separator:" · ") : nil),
            coreField("说明", partitions != nil || valid ? "mGPU 是驱动报告的分组。晶粒与核心数分别按各自来源读取，不相乘。" : nil))
    }

    static func model(_ row: Map) -> String? { coreString(row["sppci_model"]) ?? coreString(row["_name"]) }
    static func vendor(_ row: Map) -> String? {
        guard let text = coreString(row["spdisplays_vendor"] ?? row["sppci_vendor"]) else { return nil }
        if let name = HardwareVendors.pciToken(text) { return name }
        for prefix in ["sppci_vendor_", "spdisplays_vendor_"] where text.hasPrefix(prefix) {
            return String(text.dropFirst(prefix.count))
        }
        return text
    }

    // An explicit registry ID takes precedence. Only use a unique matching
    // model when neither side presents a conflicting identity. No index joins.
    struct Identity {
        let id: UInt64?
        let model: String?
        let vendor: UInt64?
        init(_ id: UInt64?, _ model: String?, _ vendor: UInt64? = nil) {
            self.id = id == 0 || id == .max ? nil : id
            self.model = model?.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator:" ")
            self.vendor = vendor
        }
    }
    static func pairs(_ reports: [Identity], _ drivers: [Identity]) -> [Int:Int] {
        func compatible(_ x: Identity, _ y: Identity) -> Bool {
            if let a = x.vendor, let b = y.vendor, a != b { return false }
            if let a = x.id, let b = y.id, a != b { return false }
            return true
        }
        var result: [Int:Int] = [:]
        for (i,row) in reports.enumerated() {
            guard let id = row.id, reports.filter({ $0.id == id }).count == 1 else { continue }
            let matches = drivers.indices.filter { drivers[$0].id == id }
            if matches.count == 1, let j = matches.first, compatible(row,drivers[j]) { result[i] = j }
        }
        let remaining = reports.indices.filter { result[$0] == nil }
        let candidates = drivers.indices.filter { !result.values.contains($0) }
        for i in remaining {
            let row = reports[i]
            guard let text = row.model, !text.isEmpty,
                  remaining.filter({ reports[$0].model == text }).count == 1 else { continue }
            let matches = candidates.filter { drivers[$0].model == text && compatible(row,drivers[$0]) }
            guard matches.count == 1, let j = matches.first else { continue }
            // An ambiguous or conflicting explicit ID cannot be repaired by a name.
            if let id = row.id, reports.filter({ $0.id == id }).count > 1 || drivers.contains(where: { $0.id == id }) { continue }
            if let id = drivers[j].id, drivers.filter({ $0.id == id }).count > 1 || reports.contains(where: { $0.id == id }) { continue }
            result[i] = j
        }
        return result
    }
    static func aggregateBadge(_ reports: [Map], entries: Int) -> String {
        if reports.count == 1, let row = reports.first, let count = counts(row,nil,nil,[:]).first {
            return "\(count.1) 核"
        }
        return "\(entries) 条记录"
    }
}

private extension CoreEntry {
    var gpuProvider: CoreEntry? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(object, kIOServicePlane, &parent) == KERN_SUCCESS, parent != 0 else { return nil }
        return CoreEntry(taking: parent)
    }
    var gpuDevice: Bool {
        if isDevice("sgx") || isDevice("gpu") { return true }
        let label = text("compatible")?.lowercased() ?? ""
        return label.hasPrefix("gpu,") || label.hasPrefix("sgx,")
    }
    var acceleratorClass: String? {
        text("IOClass") ?? (IOObjectCopyClass(object)?.takeRetainedValue() as String?)
    }
}

private func coreGPU(_ records: [[String: Any]], devices: [CoreEntry], product: CoreEntry?) -> [HWNode] {
    typealias Entry = (tree: CoreEntry?, driver: CoreEntry?, metal: MTLDevice?)
    let hardware = devices.filter(\.gpuDevice)
    var entries = [Entry]()
    var seen = Set<UInt64>(), providers = Set<UInt64>()
    func register(_ driver: CoreEntry, provider: CoreEntry?) {
        guard let id = driver.identifier, seen.insert(id).inserted else { return }
        if let key = provider?.identifier { providers.insert(key) }
        entries.append((provider,driver,nil))
    }
    for tree in hardware {
        for driver in tree.children(kIOServicePlane) where driver["gpu-core-count"] != nil ||
            driver["GPUConfigurationVariable"] != nil || driver["MetalPluginName"] != nil ||
            IOObjectConformsTo(driver.object, "IOAccelerator") != 0 || IOObjectConformsTo(driver.object,"AGXAccelerator") != 0 {
            register(driver,provider:tree)
        }
    }
    for type in ["AGXAccelerator", "IOAccelerator"] {
        for driver in CoreEntry.services(type) {
            if let id = driver.identifier, seen.contains(id) { continue }
            var parent = driver.gpuProvider
            for _ in 0..<8 {
                guard let node = parent, !node.gpuDevice else { break }
                parent = node.gpuProvider
            }
            register(driver,provider:parent?.gpuDevice == true ? parent : nil)
        }
    }
    for tree in hardware where !providers.contains(tree.identifier ?? 0) { entries.append((tree,nil,nil)) }
    // MTLCopyAllDevices can still supply a model and architecture when the
    // profiler or accelerators are inaccessible. Join only by registry ID.
    for gpu in MTLCopyAllDevices() {
        if gpu.registryID != 0, let i = entries.firstIndex(where: { $0.driver?.identifier == gpu.registryID }) {
            entries[i].metal = gpu
        } else {
            entries.append((nil,nil,gpu))
        }
    }
    guard !records.isEmpty || !entries.isEmpty else { return [] }

    func node(_ gpu: [String: Any], _ pair: Entry) -> HWNode {
        let device = pair.tree, current = pair.driver
        let model = coreString(gpu["sppci_model"]) ?? pair.metal?.name ?? current?.text("model") ?? device?.text("model") ?? GPUFacts.model(gpu)
        let architecture = GPUFacts.runtimeName(pair.metal)
        let code = GPUFacts.architectureCode(architecture)
        let config = current?["GPUConfigurationVariable"] as? [String:Any] ?? [:]
        let counts = GPUFacts.counts(gpu, current?["gpu-core-count"], device?["gpu-core-count"], config)
        let selected = counts.first
        let conflict = Set(counts.map { $0.1 }).count > 1
        let stats = current?["PerformanceStatistics"] as? [String:Any] ?? [:]
        let table = CoreClocks.MHz(device?["perf-states"], count: device?.number("perf-state-count") ?? device?.number("gpu-num-perf-states"))
        let metal = coreString(gpu["spdisplays_metal"]) ?? coreString(gpu["spdisplays_metal_family"]) ?? coreString(gpu["spdisplays_mtlgpufamilysupport"])
        let metalName = metal?.replacingOccurrences(of:"spdisplays_metal",with:"Metal ")
        let vendor = GPUFacts.vendor(gpu) ?? current?.text("vendor") ?? device?.text("manufacturer")
        let vendorID = GPUFacts.unsigned(current?["vendor-id"] ?? device?["vendor-id"] ?? gpu["sppci_vendor-id"])
        var identity = coreGroup("图形处理器",
            coreField("芯片型号", model),
            coreField("架构代号 · Metal", code ?? architecture),
            coreNumber("核心数", selected?.1),
            coreField("核心数来源", selected?.0),
            coreField("核心数差异", conflict ? "各来源的统计范围可能不同。主值按来源优先级选取，不累计各节点。" : nil),
            coreField("厂商", vendor),
            coreField("厂商编号", vendorID.map { "0x" + String($0, radix:16, uppercase:true) }),
            coreField("设备树名称", device?.name),
            coreNumber("晶粒编号", device?.die),
            coreField("设备树兼容标识", device?.text("compatible")),
            coreField("总线", (gpu["sppci_bus"] as? String) == "spdisplays_builtin" ? "内建" : coreString(gpu["sppci_bus"])),
            coreField("Metal 支持", metal == "spdisplays_supported" ? "支持" : metalName),
            coreField("图形特性集", device != nil ? product?.text("graphics-featureset-class") : nil),
            coreField("显存", coreString(gpu["spdisplays_vram"]) ?? coreString(gpu["spdisplays_vram_shared"])))
        identity.fields += HardwareVendors.fields(.pci,id:gpu["sppci_vendor-id"],label:"PCI 厂商 ID 持有者")
        let groups = [
            identity,
            GPUFacts.metalDetails(pair.metal),
            GPUFacts.architecture(config,metalClass:current?.text("MetalPluginClassName")),
            HWGroup("核心数字段核对", counts.count > 1 ? counts.map { HWField($0.0,String($0.1)) } : []),
            HWGroup("固件频率档位", CoreClocks.fields(table, (device?.name ?? "GPU") + " / perf-states")),
            coreGroup("驱动与 Metal",
                coreField("驱动类", current?.acceleratorClass),
                coreField("驱动报告型号", current?.text("model")),
                coreField("驱动标识符", current?.text("CFBundleIdentifier") ?? current?.text("CFBundleIdentifierKernel")),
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
        return HWNode("图形处理器 GPU", subtitle: coreJoined(model ?? device?.name, code, table.last.map { "最高档 \($0) MHz" }),
                      icon: "square.3.layers.3d", badge: selected.map { "\($0.1) 核" } ?? "", groups: groups.filter { !$0.fields.isEmpty })
    }

    let profiles = records.map { row in
        GPUFacts.Identity(GPUFacts.unsigned(row["IORegistryEntryID"] ?? row["spdisplays_registry_id"]),
                          GPUFacts.model(row), GPUFacts.unsigned(row["sppci_vendor-id"]))
    }
    let drivers = entries.map { pair in
        GPUFacts.Identity(pair.driver?.identifier ?? pair.metal?.registryID, pair.metal?.name ?? pair.driver?.text("model") ?? pair.tree?.text("model"),
                          GPUFacts.unsigned(pair.driver?["vendor-id"] ?? pair.tree?["vendor-id"]))
    }
    let pairs = GPUFacts.pairs(profiles,drivers)
    var children = records.enumerated().map { i, row -> HWNode in
        var item = node(row, pairs[i].map { entries[$0] } ?? (nil,nil,nil))
        item.title = "GPU · 系统报告 \(i + 1)"
        return item
    }
    for i in entries.indices where !pairs.values.contains(i) {
        var item = node([:], entries[i])
        item.title = "GPU · 注册表节点 \(i + 1)"
        children.append(item)
    }
    if children.count == 1 {
        children[0].title = "图形处理器 GPU"
        return children
    }
    // A single logical GPU may span multiple dies. The headline uses its
    // reported total only, never the sum of arbitrary accelerator entries.
    let headline = GPUFacts.aggregateBadge(records,entries:children.count)
    let caption = records.count == 1 ? GPUFacts.model(records[0]) : nil
    return [HWNode("图形处理器 GPU", subtitle: caption ?? "分来源列出", icon: "square.3.layers.3d", badge: headline,
        groups: [HWGroup("系统与设备树", [
            HWField("系统报告条目", String(records.count)), HWField("注册表节点", String(entries.count)),
            HWField("已核对关联", String(pairs.count)),
            HWField("说明", "一个逻辑 GPU 可跨多个晶粒。无法唯一关联时分开列出，不合计核心数。")
        ])], children: children)]
}

#if DIAGNOSTICS
func verifyGPUProfiles() {
    typealias ID = GPUFacts.Identity
    let a = ID(10,"same"), b = ID(11,"Same")
    precondition(GPUFacts.pairs([a],[ID(nil,"same"),a]) == [0:1])
    precondition(GPUFacts.pairs([ID(10,"gpu"),ID(nil,"same")],[a]) == [0:0])
    precondition(GPUFacts.pairs([a,ID(nil,"same")],[b,a]) == [0:1,1:0])
    precondition(GPUFacts.pairs([a,a],[a]).isEmpty)
    precondition(GPUFacts.pairs([a],[a,a]).isEmpty)
    precondition(GPUFacts.aggregateBadge([[:]],entries:2) == "2 条记录")
    precondition(GPUFacts.aggregateBadge([["sppci_cores":32]],entries:2) == "32 核")
    precondition(GPUFacts.aggregateBadge([["sppci_cores":8],["sppci_cores":12]],entries:2) == "2 条记录")
    precondition(GPUFacts.architectureCode("applegpu_g42s") == "G42S")
    precondition(GPUFacts.architectureCode("AGXAcceleratorG42X") == nil)
    precondition(GPUFacts.architectureCode("applegpu_new_format") == nil)
    precondition(GPUFacts.pairs([a,b],[b,a]) == [0:1,1:0])
    precondition(GPUFacts.pairs([ID(nil,"same")],[a,b]).isEmpty)
    precondition(GPUFacts.pairs([ID(nil,"x"),ID(nil,"x")],[ID(nil,"X")]).isEmpty)
    precondition(GPUFacts.pairs([ID(nil,"x",1)],[ID(nil,"X",2)]).isEmpty)
    precondition(GPUFacts.pairs([ID(nil,nil)],[ID(nil,nil)]).isEmpty)
    for order in 1...6 {
        for variant in [""," Pro"," Max"," Ultra"] {
            let name = "Apple M\(order)" + variant
            let model = GPUFacts.model(["sppci_model":name])
            precondition(GPUFacts.pairs([ID(nil,model)],[ID(12,name.lowercased())]) == [0:0])
        }
    }
    let config: GPUFacts.Map = ["num_cores":32, "num_mgpus":2, "core_mask_list":[255,63], "gpu_gen":42,"gpu_var":"Q","usc_gen":7]
    let counts = GPUFacts.counts(["sppci_cores":"14 cores"], Data([14,0,0,0]), nil, config)
    precondition(counts.map { $0.1 } == [14,14,32])
    precondition(GPUFacts.counts(["sppci_cores":true], 0, nil, [:]).isEmpty)
    precondition(GPUFacts.counts(["sppci_cores":"0"], "0x0a", nil, [:]).first?.1 == 10)
    let fields = GPUFacts.architecture(config,metalClass:"AGXG42QDevice").fields.map(\.value)
    precondition(fields.contains("G42Q") && fields.contains("8 + 6") && fields.contains("7"))
    precondition(GPUFacts.architecture([:],metalClass:"AGXAcceleratorG42X").fields.isEmpty)
    print("PASS GPU identities, per-source counts, masks, die ambiguity and device-class identifiers")
}
#endif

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
            coreField("制造商", device.text("manufacturer") ?? device.text("vendor-name") ?? driver?.text("Manufacturer")),
            coreField("芯片型号",device.text("model") ?? driver?.text("Model Number")),
            coreField("设备厂商 ID",device.number("vendor-id").map(coreHex)),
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

func collectCore(_ displays: DisplaySnapshot = DisplaySnapshot()) -> [HWNode] {
    let tree = CoreEntry("/")
    let chosen = CoreEntry("/chosen")
    let product = CoreEntry("/product")
    let roots = tree?.children() ?? []
    // Some packages enumerate several SoC trees with local, repeating IDs.
    func isContainer(_ node: CoreEntry) -> Bool { node.isDevice("die") || node.isDevice("soc") }
    let top = roots + roots.filter(isContainer).flatMap { $0.children() }
    var arms = top.filter { $0.isDevice("arm-io") || $0.isDevice("arm-io-die") }
    if arms.isEmpty, let bus = CoreEntry("/arm-io") { arms = [bus] }
    let arm = arms.first
    let immediate = arms.flatMap { $0.children() }
    let devices = immediate + immediate.filter(isContainer).flatMap { $0.children() }
    func busValues(_ read: (CoreEntry) -> String?) -> String? {
        let values = arms.compactMap(read)
        guard !values.isEmpty else { return nil }
        if Set(values).count == 1 { return values.first }
        return arms.enumerated().compactMap { index,bus in read(bus).map { "节点 \(index+1) · " + $0 } }.joined(separator:"、")
    }
    let clocks = devices.filter { $0.isDevice("pmgr") }.map { CoreClocks($0) }
    // SPHardwareDataType may block while it queries Activation Lock. On Apple
    // Silicon the device tree already exposes the identifiers and boot stages.
    let types = ["SPSoftwareDataType", "SPMemoryDataType"]
    var profile: [String: [[String: Any]]] = [:]
    if let data = runCommand("/usr/sbin/system_profiler", ["-json", "-detailLevel", "mini"] + types, timeout: 8),
       let sections = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        for key in types { profile[key] = sections[key] as? [[String: Any]] }
    }
    let brand = coreString(coreSys("machdep.cpu.brand_string"))
    let soc = product?.text("product-soc-name")
    let needsHardware = product?.text("product-name") == nil || (soc == nil && brand == nil)
    let hw = needsHardware ? (profiler("SPHardwareDataType", timeout: 12).first ?? [:]) : [:]
    let os = profile["SPSoftwareDataType"]?.first ?? [:]
    let model = coreString(hw["machine_model"]) ?? tree?.text("model") ?? coreString(coreSys("hw.model")) ?? "未报告"
    let name = coreString(hw["machine_name"]) ?? product?.text("product-name")?.components(separatedBy: " (").first ?? "Mac"
    let identity = ChipIdentity(brand:brand,product:soc,report:coreString(hw["chip_type"]))
    let chip = identity.model
    let banks = profile["SPMemoryDataType"] ?? profiler("SPMemoryDataType",timeout:4)
    let total = banks.count == 1 ? coreString(banks.first?["SPMemoryDataType"]) : nil
    let bytes = coreCount("hw.memsize") ?? corePositive(Int(exactly: ProcessInfo.processInfo.physicalMemory))
    let memory = coreString(hw["physical_memory"]) ?? total ?? bytes.map(coreBytes) ?? "未报告"
    let version = ProcessInfo.processInfo.operatingSystemVersion
    let system = coreString(os["os_version"]) ?? "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    let modelPart = tree?.text("model-number").map { part -> String in
        guard let region = tree?.text("region-info"), !part.hasSuffix(region), !part.contains("/") else { return part }
        return part + region
    }
    let cpuTrees = (top + devices).filter { $0.isDevice("cpus") }
    let cpu = coreCPU(chip, cpus: cpuTrees.isEmpty ? [CoreEntry("/cpus")].compactMap { $0 } : cpuTrees, clocks: clocks)
    let gpus = coreGPU(displays.load(), devices: devices, product: product)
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
            coreField("系统处理器型号", identity.brand),
            coreField("产品 SoC 名称", identity.product),
            coreField("系统报告芯片", identity.report),
            coreField("CPU 家族代号", CPUFamily.name(coreNum("hw.cpufamily"))),
            coreField("平台代号", tree?.text("platform-name") ?? arm?.text("platform-name")),
            coreField("SoC 代际", busValues { $0.text("soc-generation") }),
            coreField("芯片编号", chosen?.number("chip-id").map(coreHex)),
            coreField("芯片修订号", busValues { $0.number("chip-revision").map(coreHex) }),
            coreField("主板编号", chosen?.number("board-id").map(coreHex)),
            coreField("硬件目标", tree?.text("target-type") ?? coreString(coreSys("hw.targettype"))),
            coreField("硬件子型号", tree?.text("target-sub-type")),
            coreField("无线芯片标识", product?.text("wifi-chipset")),
            coreField("平台驱动", busValues { $0.driver?.text("CFBundleIdentifier") })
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
            coreField("制造商", tree?.text("manufacturer") ?? product?.text("manufacturer")),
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
