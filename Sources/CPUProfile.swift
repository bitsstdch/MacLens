// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation

// Names describe the running system. No retail model, generation or machine
// identifier determines a core count, performance class, vendor or clock.
struct ChipIdentity {
    let brand, product, report: String?
    var model: String {
        let choices = [brand, report, product].compactMap { value -> String? in
            guard let text = value?.trimmingCharacters(in:.whitespacesAndNewlines), !text.isEmpty,
                  !["unknown","unnamed","n/a","未报告"].contains(text.lowercased()) else { return nil }
            return text
        }
        let apple = choices.filter { $0.range(of: #"(?i)^Apple\s+M\d+(?:\s|$)"#,options:.regularExpression) != nil }
        guard let first = apple.first else { return choices.first ?? "未报告" }
        // A generic brand may omit a suffix that another source includes.
        let refinements = Set(apple.filter { $0.lowercased().hasPrefix(first.lowercased() + " ") })
        return refinements.count == 1 ? refinements.first ?? first : first
    }
}

// ARM family names from CPUFAMILY_ARM_* in the local Darwin SDK's mach/machine.h.
// The label describes a CPU family, not the SoC or every core in that family.
enum CPUFamily {
    static let names: [UInt32:String] = [
        0xe73283ae: "9",
        0x8ff620d8: "11",
        0x53b005f5: "XSCALE",
        0xbd1b0ae9: "12",
        0x0cc90e64: "13",
        0x96077ef1: "14",
        0xa8511bca: "15",
        0x1e2d6381: "SWIFT",
        0x37a09642: "CYCLONE",
        0x2c91a47e: "TYPHOON",
        0x92fb37c8: "TWISTER",
        0x67ceee93: "HURRICANE",
        0xe81e7ef6: "MONSOON_MISTRAL",
        0x07d34b9f: "VORTEX_TEMPEST",
        0x462504d2: "LIGHTNING_THUNDER",
        0x1b588bb3: "FIRESTORM_ICESTORM",
        0xda33d83d: "BLIZZARD_AVALANCHE",
        0x8765edea: "EVEREST_SAWTOOTH",
        0xfa33415e: "IBIZA",
        0x72015832: "PALMA",
        0x2876f5b5: "COLL",
        0x5f4dea93: "LOBOS",
        0x6f5129ac: "DONAN",
        0x17d5b93a: "BRAVA",
        0x75d4acb9: "TAHITI",
        0x204526d0: "TUPAI",
        0x1d5a87e8: "HIDRA",
        0xf76c5b1a: "SOTRA",
        0xab345f09: "THERA",
        0x01d7a72b: "TILOS",
        0x6d0ccb0c: "KOMODO",
        0x7db56df1: "BORNEO",
        0x37652b0c: "NEVIS",
    ]
    static let subfamilies = [1:"HP", 2:"HG", 3:"M", 4:"HS", 5:"HC_HD", 6:"HA"]
    static func symbol(_ id: Int?) -> String? {
        guard let id, id >= Int(Int32.min), id <= Int(UInt32.max) else { return nil }
        return names[UInt32(truncatingIfNeeded:id)]
    }
    static func name(_ id: Int?) -> String? {
        symbol(id)?.split(separator:"_").map { $0.capitalized }.joined(separator:" / ")
    }
    static func coreName(_ family: Int?, compatible: String?) -> String? {
        // Reused driver strings frequently name an older generation. Only
        // decode when the SDK explicitly lists the matched core in a pair.
        guard let parts = symbol(family)?.lowercased().split(separator:"_"), parts.count == 2,
              let ids = compatible?.lowercased().components(separatedBy:" · ") else { return nil }
        let hits = parts.filter { ids.contains("apple," + $0) }
        return hits.count == 1 ? hits.first?.capitalized : nil
    }
}

struct CPUCore {
    let logical, physical, die, cluster, localCluster, logicalCluster, slot, l2, cacheID: Int?
    let kind, compatible, state, status, name: String?
    init(_ value: (String) -> Any?) {
        func id(_ key: String) -> Int? {
            guard let n = coreInt(value(key)), (0..<Int(UInt32.max)).contains(n) else { return nil }
            return n
        }
        logical = id("logical-cpu-id")
        physical = id("cpu-id")
        die = id("die-id")
        cluster = id("cluster-id")
        localCluster = id("die-cluster-id")
        logicalCluster = id("logical-cluster-id")
        slot = id("cluster-core-id")
        cacheID = id("l2-cache-id")
        l2 = corePositive(id("l2-cache-size"))
        kind = coreString(value("cluster-type"))
        compatible = coreString(value("compatible"))
        state = coreString(value("state"))
        status = coreString(value("status"))
        name = coreString(value("name"))
    }
    var enabled: Bool {
        ![status,state].compactMap { $0?.lowercased() }.contains {
            $0 == "disabled" || $0 == "fail" || $0 == "failed" || $0.hasPrefix("fail-")
        }
    }
    var number: Int? { logical ?? physical }
}

struct CPUClass {
    let index: Int
    let name: String?
    let count, available, threads, l1i, l1d, l2, shared, l3: Int?
    init(_ i: Int, _ read: (String) -> Any?) {
        index = i
        let prefix = i >= 0 ? "hw.perflevel\(i)." : "hw."
        func number(_ key: String) -> Int? { corePositive(coreInt(read(prefix + key))).flatMap { $0 < Int(UInt32.max) ? $0 : nil } }
        name = i >= 0 ? coreString(read(prefix + "name")) : nil
        available = number("physicalcpu")
        count = number("physicalcpu_max") ?? available
        threads = number("logicalcpu_max") ?? number("logicalcpu")
        l1i = number("l1icachesize")
        l1d = number("l1dcachesize")
        l2 = number("l2cachesize")
        shared = number("cpusperl2")
        l3 = number("l3cachesize")
    }
    var title: String {
        guard index >= 0 else { return "处理器" }
        let labels = ["super":"超级核心","performance":"性能核心","efficiency":"能效核心"]
        return name.flatMap { labels[$0.lowercased()] ?? $0 } ?? "性能层级 \(index)"
    }
    var info: HWGroup {
        coreGroup(title + "与缓存",
            coreField("系统分组", index >= 0 ? coreJoined(name,"perflevel\(index)") : nil),
            coreNumber("物理核心", count),
            coreNumber("当前可用核心", available == count ? nil : available),
            coreNumber("逻辑处理器", threads),
            coreField("L1 指令缓存", l1i.map(coreBytes)),
            coreField("L1 数据缓存", l1d.map(coreBytes)),
            coreField("L2 缓存", l2.map(coreBytes)),
            coreNumber("每组 L2 共享核心数", shared),
            coreField("L3 缓存", l3.map(coreBytes)))
    }
}

struct CPUCluster {
    let die, id: Int?
    let members: [CPUCore]
    func common<T: Equatable>(_ field: KeyPath<CPUCore,T?>) -> T? {
        guard let value = members.first?[keyPath:field], members.allSatisfy({ $0[keyPath:field] == value }) else { return nil }
        return value
    }
    var kind: String? { common(\.kind) }
    var l2: Int? { common(\.l2) }
    var ids: String { members.compactMap(\.logical).sorted().map(String.init).joined(separator:" · ") }
}

struct CPUProfile {
    let family, count, available, threads: Int?
    let countSource: String?
    let cores: [CPUCore]
    let levels: [CPUClass]
    let clusters: [CPUCluster]
    let complete, levelsComplete, uniqueCPUs: Bool
    let disabled: Int
    let reportedClusters: Int?

    init(_ records: [CPUCore], reported: Int?, multipleRoots: Bool = false, read: (String) -> Any?) {
        func number(_ key: String) -> Int? { corePositive(coreInt(read(key))).flatMap { $0 < 65536 ? $0 : nil } }
        family = coreInt(read("hw.cpufamily"))
        let active = records.filter(\.enabled).sorted { ($0.die ?? -1, $0.number ?? .max) < ($1.die ?? -1, $1.number ?? .max) }
        disabled = records.count - active.count
        cores = active
        reportedClusters = corePositive(reported)
        available = number("hw.physicalcpu")
        let configured = ["hw.physicalcpu_max","machdep.cpu.core_count","hw.physicalcpu"].compactMap { key in
            number(key).map { (key, $0) }
        }.first
        threads = number("hw.logicalcpu_max") ?? number("hw.logicalcpu") ?? number("hw.ncpu")
        let n = min(number("hw.nperflevels") ?? 64, 64)
        let list = (0..<n).compactMap { i -> CPUClass? in
            let level = CPUClass(i,read)
            return level.count != nil || level.name != nil || level.l2 != nil ? level : nil
        }
        levels = list
        let allCounts = list.compactMap(\.count)
        levelsComplete = allCounts.count == list.count && !list.isEmpty &&
            (number("hw.nperflevels") ?? list.count) == list.count &&
            list.enumerated().allSatisfy { $0.offset == $0.element.index } &&
            allCounts.allSatisfy { $0 < 65536 }
        let sum = levelsComplete ? allCounts.reduce(0,+) : nil
        count = configured?.1 ?? sum ?? corePositive(active.count)
        countSource = configured?.0 ?? (sum != nil ? "系统核心分组之和" : (active.isEmpty ? nil : "设备树可用节点"))
        // Use a *single* cluster ID namespace per snapshot. For partial
        // descriptions prefer separate CPU records to mixing local/global IDs.
        struct Key: Hashable { let die, cluster: Int? }
        let fields: [KeyPath<CPUCore,Int?>] = [\.logicalCluster, \.cluster, \.localCluster]
        let incompleteDies = active.contains { $0.die == nil } && (multipleRoots || active.contains { $0.die != nil })
        let field = fields.first { path in
            !incompleteDies && active.allSatisfy { $0[keyPath:path] != nil } && (path != \CPUCore.localCluster || active.allSatisfy { $0.die != nil })
        }
        let groups = Dictionary(grouping:active) { core in Key(die:core.die, cluster:field.flatMap { core[keyPath:$0] }) }
        var result: [CPUCluster] = []
        for (key,items) in groups {
            let item = CPUCluster(die:key.die,id:key.cluster,members:items)
            let inconsistent = fields.contains { path in Set(items.compactMap { $0[keyPath:path] }).count > 1 }
            if key.cluster == nil || inconsistent || Set(items.compactMap(\.kind)).count > 1 {
                result.append(contentsOf:items.map { CPUCluster(die:$0.die,id:nil,members:[$0]) })
            } else { result.append(item) }
        }
        clusters = result.sorted {
            ($0.die ?? -1, $0.id ?? .max, $0.members.first?.number ?? .max)
            < ($1.die ?? -1, $1.id ?? .max, $1.members.first?.number ?? .max)
        }
        let ids = active.compactMap(\.logical)
        let physical = active.compactMap { item in item.physical.map { Key(die:item.die,cluster:$0) } }
        uniqueCPUs = !incompleteDies &&
            (Set(ids).count == ids.count) && (ids.isEmpty || ids.count == active.count) &&
            (!ids.isEmpty || physical.count == active.count && Set(physical).count == physical.count)
        complete = uniqueCPUs && (reportedClusters == nil || reportedClusters == result.count) && sum == active.count && count == active.count &&
            result.allSatisfy { $0.id != nil && $0.kind != nil && $0.l2 != nil }
    }

    // P and M (or E) are hardware tags, not localized role names. Match
    // complete, mutually unique groups by count and cache geometry.
    var roles: [String:String] {
        guard complete else { return [:] }
        let byKind = Dictionary(grouping:clusters, by:{ $0.kind ?? "" })
        guard byKind.count == levels.count else { return [:] }
        var result = [String:String](), used = Set<Int>()
        for (kind,items) in byKind {
            let total = items.reduce(0) { $0 + $1.members.count }
            let choices = levels.filter { level in
                level.count == total && level.name != nil &&
                    items.allSatisfy { $0.l2 == level.l2 && $0.members.count <= (level.shared ?? Int.max) }
            }
            guard choices.count == 1, let candidate = choices.first, used.insert(candidate.index).inserted else { return [:] }
            result[kind] = candidate.title
        }
        return result
    }
    // Older systems may expose no performance-level names. A verified
    // architecture pair remains useful without guessing the scheduling role.
    var coreNames: String? {
        guard uniqueCPUs, cores.count == count, !cores.isEmpty else { return nil }
        let names = cores.compactMap { CPUFamily.coreName(family,compatible:$0.compatible) }
        guard names.count == cores.count else { return nil }
        let grouped = Dictionary(grouping:names,by:{ $0 })
        return grouped.keys.sorted().map { "\(grouped[$0]?.count ?? 0) × " + $0 }.joined(separator:" · ")
    }

    var breakdown: String? {
        let sizes = levels.compactMap(\.count)
        guard levelsComplete,
              sizes.reduce(0,+) == count else { return nil }
        return zip(sizes,levels).map { "\($0.0) 个\($0.1.title)" }.joined(separator:" · ")
    }
}
