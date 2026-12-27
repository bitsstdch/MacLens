// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation
import IOKit
import AppKit

enum Area: String, CaseIterable, Codable, Identifiable, Sendable {
    case overview, live, core, thunderbolt, usb, network, peripherals, storage, power, drivers
    var id: String { rawValue }
    var label: String {
        switch self {
        case .overview: return "总览"
        case .live: return "实时功耗"
        case .core: return "整机与芯片"
        case .thunderbolt: return "雷电与 USB4"
        case .usb: return "USB 拓扑"
        case .network: return "网络接口"
        case .peripherals: return "显示与外设"
        case .storage: return "存储与 PCIe"
        case .power: return "电源与散热"
        case .drivers: return "驱动程序"
        }
    }
    var icon: String {
        switch self {
        case .overview: return "square.grid.2x2.fill"
        case .live: return "waveform.path.ecg"
        case .core: return "cpu"
        case .thunderbolt: return "bolt.horizontal.circle"
        case .usb: return "point.3.connected.trianglepath.dotted"
        case .network: return "network"
        case .peripherals: return "display.2"
        case .storage: return "externaldrive"
        case .power: return "battery.100percent"
        case .drivers: return "square.stack.3d.up"
        }
    }
    static let hardware: [Area] = [.core, .thunderbolt, .usb, .network, .peripherals, .storage, .power, .drivers]
    func read(displays: DisplaySnapshot = DisplaySnapshot()) -> [HWNode] {
        switch self {
        case .overview, .live: return []
        case .core: return collectCore(displays)
        case .thunderbolt: return collectThunderbolt()
        case .usb: return collectUSB()
        case .network: return collectNetwork()
        case .peripherals: return collectPeripherals(displays)
        case .storage: return collectStorage()
        case .power: return collectPower()
        case .drivers: return collectDrivers()
        }
    }
}

extension HWField {
    var isPrivate: Bool {
        if sensitive { return true }
        let n = name.lowercased()
        if n == "iserialnumber" { return false }
        return n == "serial" || ["serial number", "serialnumber", "serial_num", "序列号", "uuid", "udid", "ssid", "mac 地址", "mac地址", "蓝牙地址", "硬件地址", "ip 地址", "ip地址", "ipv4 地址", "ipv6 地址", "ecid", "主机名", "用户名", "唯一标识符"].contains(where: n.contains)
    }
    func shown(_ visible: Bool) -> String { !visible && isPrivate ? "••••••••" : value }
}

struct Device: Identifiable, Sendable {
    let area: Area
    let id: String
    let parents: [String]
    let path: [String]
    let node: HWNode
    var depth: Int { parents.count }
    let index: String
    var parent: String? { parents.last }
    var hasChildren: Bool { !node.children.isEmpty }
    func field(_ name: String) -> String? {
        for g in node.groups {
            if let f = g.fields.first(where: { $0.name == name && !$0.isPrivate }) { return f.value }
        }
        return nil
    }
    func reidentified(in candidates: [Device]) -> Device? {
        let keys: [String]
        switch area {
        case .usb: keys = ["注册表条目 ID","位置 ID"]
        case .network: keys = ["BSD 接口"]
        case .drivers: keys = ["标识符"]
        case .storage: keys = ["注册表 ID","物理磁盘","设备标识"]
        case .thunderbolt: keys = ["传输路径","物理接口标识"]
        case .peripherals: keys = ["系统路径","位置 ID"]
        default: keys = []
        }
        let same = candidates.filter { $0.node.title == node.title && $0.depth == depth }
        for key in keys {
            guard let value = field(key), !value.isEmpty else { continue }
            let found = same.filter { $0.field(key) == value }
            if found.count == 1 { return found.first }
        }
        let entries = same.filter { $0.path == path }
        if entries.count == 1 { return entries.first }
        return entries.first { $0.id == id && $0.node.subtitle == node.subtitle }
    }
    func match(_ words: [String]) -> Bool { words.allSatisfy { index.contains($0) } }
    func report(_ visible: Bool) -> String {
        var lines = [(path + [node.title]).joined(separator: "  ›  "), node.subtitle, node.badge].filter { !$0.isEmpty }
        for g in node.groups where !g.fields.isEmpty {
            lines.append("\n〔\(g.title)〕")
            lines += g.fields.map { "\($0.name)    \($0.shown(visible))" }
        }
        return lines.joined(separator: "\n")
    }
}
struct SectionData: Sendable {
    let date = Date()
    var roots: [HWNode]
    var items: [Device] = []
    init(_ area: Area, _ nodes: [HWNode]) {
        roots = nodes
        func flatten(_ list: [HWNode], _ prefix: String, _ parents: [String], _ path: [String]) {
            for (i, node) in list.enumerated() {
                let key = prefix + "/\(i)"
                var text = [node.title, node.subtitle, node.badge]
                for g in node.groups {
                    text.append(g.title)
                    for f in g.fields { text.append(f.name); if !f.isPrivate { text.append(f.value) } }
                }
                let item = Device(area: area, id: key, parents: parents, path: path, node: node,
                                  index: text.joined(separator: "\n").lowercased())
                items.append(item)
                flatten(node.children, key, parents + [key], path + [node.title])
            }
        }
        flatten(nodes, area.id, [], [])
    }
}

private func augment(_ node: HWNode) -> HWNode {
    var result = node
    var add: [HWField] = []
    var known = Set<String>()
    for group in node.groups {
        for field in group.fields {
            let value = field.value
            if !field.isPrivate, value.contains("."), value.count < 180, !value.contains(" "),
               known.insert(value).inserted, let version = driverBundleVersion(value) {
                add.append(HWField(value, version))
            }
        }
    }
    if !add.isEmpty { result.groups.append(HWGroup("本机驱动包版本", add)) }
    result.children = node.children.map(augment)
    return result
}

private func connectors() -> [UInt64] {
    var result = [UInt64]()
    for name in ["IOUSBHostDevice", "IOThunderboltSwitch", "IOThunderboltPort", "IOPCIDevice", "IONVMeController", "IODisplayConnect", "IOEthernetInterface", "IOMedia"] {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(mach_port_t(0), IOServiceMatching(name), &iter) == KERN_SUCCESS else { continue }
        while true {
            let item = IOIteratorNext(iter)
            if item == 0 { break }
            var id: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(item, &id) == KERN_SUCCESS { result.append(id) }
            IOObjectRelease(item)
        }
        IOObjectRelease(iter)
    }
    return result.sorted()
}

final class Inventory: ObservableObject {
    @Published private(set) var data: [Area:SectionData] = [:]
    @Published private(set) var loading = Set<Area>()
    @Published var visible = false
    @Published var tab: Area = .overview
    @Published var query = ""
    @Published var selection: [Area:String] = [:]
    @Published var toast: String?
    @Published var expanded = [Area: Set<String>]()
    private var toastID = UUID()
    private let workers: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 4
        q.qualityOfService = .userInitiated
        return q
    }()
    private var changes: Timer?
    private var lastConnectors: [UInt64]?
    private var pending = Set<Area>()
    private var refreshing: DispatchWorkItem?
    private var tokens: [NSObjectProtocol] = []
    func start() {
        guard changes == nil else { return }
        reload()
        lastConnectors = connectors()
        changes = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            guard let self else { return }
            if NSApp.isActive && [.network, .power].contains(self.tab), let snapshot = self.data[self.tab],
               Date().timeIntervalSince(snapshot.date) > 45 && !self.loading.contains(self.tab) {
                self.reload([self.tab])
            }
            let now = connectors()
            if self.lastConnectors != now {
                self.lastConnectors = now
                self.schedule(Set(Area.hardware.filter { $0 != .core }))
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        tokens.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.schedule(Set(Area.hardware))
        })
        tokens.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.schedule([.core, .peripherals, .thunderbolt])
        })
    }
    func schedule(_ tabs: Set<Area>) {
        pending.formUnion(tabs)
        refreshing?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let areas = self.pending
            self.pending.removeAll()
            self.reload(Area.hardware.filter { areas.contains($0) }, retry: true)
        }
        refreshing = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
    }
    func reload(_ areas: [Area] = Area.hardware, retry: Bool = false) {
        let displays = DisplaySnapshot()
        for area in areas {
            if loading.contains(area) {
                if retry { pending.insert(area) }
                continue
            }
            loading.insert(area)
            workers.addOperation { [weak self] in
                let read = area.read(displays:displays)
                let roots = [.drivers, .usb].contains(area) ? read : read.map(augment)
                let section = SectionData(area, roots)
                DispatchQueue.main.async { [weak self] in
                    self?.completed(section, for: area)
                }
            }
        }
    }
    #if DIAGNOSTICS
    func simulate(_ area: Area, _ nodes: [HWNode]) {
        completed(SectionData(area, nodes), for: area)
    }
    #endif
    private func completed(_ section: SectionData, for area: Area) {
        let old = selected(in: area)
        let previousItems = all(area)
        let wasOpen = expanded[area] ?? []
        let oldBranches = Set(previousItems.filter { $0.hasChildren }.map(\.id))
        let previousOpen = wasOpen.isSuperset(of:oldBranches)
        data[area] = section
        loading.remove(area)
        let items = section.items
        if expanded[area] == nil || (previousOpen && area != .drivers) {
            let depth = area == .drivers ? 0 : ([.usb, .thunderbolt].contains(area) ? Int.max : 1)
            expanded[area] = Set(items.filter { $0.depth < depth && $0.hasChildren }.map(\.id))
        }
        if let old, let next = old.reidentified(in:items) {
            selection[area] = next.id
            expanded[area,default:[]].formUnion(next.parents)
        } else {
            let focus = area == .usb ? items.first(where: { $0.hasChildren }) :
                (area == .thunderbolt ? items.first(where: { $0.depth == 1 && $0.node.icon == "externaldrive.connected.to.line.below" }) : nil)
            let chosen = focus ?? items.first
            selection[area] = chosen?.id
            if let chosen { expanded[area,default:[]].formUnion(chosen.parents) }
        }
        if pending.remove(area) != nil { reload([area]) }
    }
    func all(_ area: Area) -> [Device] { data[area]?.items ?? [] }
    func selected(in area: Area) -> Device? {
        let list = all(area)
        guard let key = selection[area] else { return list.first }
        return list.first { $0.id == key } ?? list.first
    }
    func go(_ area: Area, _ device: Device? = nil) {
        query = ""
        if let device {
            selection[area] = device.id
            expanded[area, default: []].formUnion(device.parents)
        }
        tab = area
    }
    func search(_ q: String) -> [Device] {
        let words = q.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return [] }
        var top = [Device](), rest = [Device]()
        for a in Area.hardware {
            for item in all(a) where item.match(words) {
                if words.allSatisfy(item.node.title.lowercased().contains) { top.append(item) }
                else { rest.append(item) }
            }
        }
        return top + rest
    }
    func notify(_ value: String) {
        toast = value
        let token = UUID()
        toastID = token
        DispatchQueue.main.asyncAfter(deadline: .now()+2) { [weak self] in
            guard self?.toastID == token else { return }
            self?.toast = nil
        }
    }
    func copy(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        notify("已复制到剪贴板")
    }
}
