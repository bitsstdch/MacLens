// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation
import IOKit

private typealias TBDict = [String: Any]

/// No user client, device opens or writes. Only walk the two relevant IOService subtrees.
private struct TBEntry {
    var name = ""
    var driver = ""
    var p: TBDict = [:]
    var children: [TBEntry] = []
    var parents: [TBEntry] = []
    var uid: UInt64? { tbIdentifier(p["UID"]) }

    init() {}
    init(_ object: io_object_t, depth: Int) {
        var nameBuffer = [CChar](repeating: 0, count: 128)
        var classBuffer = nameBuffer
        if IORegistryEntryGetName(object, &nameBuffer) == KERN_SUCCESS { name = String(cString: nameBuffer) }
        if IOObjectGetClass(object, &classBuffer) == KERN_SUCCESS { driver = String(cString: classBuffer) }
        var raw: Unmanaged<CFMutableDictionary>?
        if IORegistryEntryCreateCFProperties(object, &raw, kCFAllocatorDefault, 0) == KERN_SUCCESS {
            p = raw?.takeRetainedValue() as? TBDict ?? [:]
        }
        if depth > 0 {
            var iterator: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(object, kIOServicePlane, &iterator) == KERN_SUCCESS else { return }
            defer { IOObjectRelease(iterator) }
            while case let child = IOIteratorNext(iterator), child != 0 {
                children.append(TBEntry(child, depth: depth - 1))
                IOObjectRelease(child)
            }
        } else if depth < 0 {
            var parent: io_registry_entry_t = 0
            if IORegistryEntryGetParentEntry(object, kIOServicePlane, &parent) == KERN_SUCCESS {
                let entry = TBEntry(parent, depth: depth + 1)
                parents = [entry] + entry.parents
                IOObjectRelease(parent)
            }
        }
    }

    static func matching(_ filter: CFMutableDictionary?, depth: Int) -> [TBEntry] {
        guard let filter else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(mach_port_t(0), filter, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var found: [TBEntry] = []
        while case let object = IOIteratorNext(iterator), object != 0 {
            var entry = TBEntry(object, depth: depth)
            if entry.driver.contains("ThunderboltController") { entry.parents = TBEntry(object, depth: -2).parents }
            found.append(entry)
            IOObjectRelease(object)
        }
        return found
    }

    /// Stop on each immediate child router, skipping internal lane/port objects.
    var routers: [TBEntry] {
        children.flatMap { child -> [TBEntry] in
            if child.driver.contains("ThunderboltSwitch") || child.name.contains("ThunderboltSwitch") { return [child] }
            return child.routers
        }
    }
    var sockets: [TBEntry] {
        var seen = Set<String>()
        return children.filter {
            let key = tbText($0.p["Socket ID"])
            return !key.isEmpty && seen.insert(key).inserted
        }
    }
}

private func tbText(_ value: Any?) -> String {
    if let s = value as? String { return s }
    if let n = value as? NSNumber {
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "是" : "否" }
        return n.stringValue
    }
    if let a = value as? [Any] { return a.map(tbText).joined(separator: "、") }
    if let data = value as? Data { return data.map { String(format: "%02X", $0) }.joined(separator: " ") }
    return ""
}
private func tbHex(_ value: Any?) -> String {
    if let n = value as? NSNumber { return String(format: "0x%04X", n.uint32Value) }
    return tbText(value)
}
private func tbFields(_ pairs: [(String, String)], from p: TBDict) -> [HWField] {
    pairs.compactMap { key, label in
        let value = tbText(p[key])
        return value.isEmpty ? nil : HWField(label, value, sensitive: key.contains("uid") || key.contains("uuid") || key.contains("Serial"))
    }
}
private func tbGroup(_ title: String, _ fields: [HWField]) -> HWGroup {
    HWGroup(title, fields.filter { !$0.value.isEmpty })
}
private func tbJoin(_ values: String...) -> String { values.filter { !$0.isEmpty }.joined(separator: " · ") }
private func tbUnique<T>(_ candidates: [T]) -> T? { candidates.count == 1 ? candidates.first : nil }
private func tbSocket(_ value: Any?) -> String {
    let s = tbText(value).trimmingCharacters(in: .whitespacesAndNewlines)
    if s.lowercased().hasPrefix("0x"), let n = UInt64(s.dropFirst(2), radix: 16) { return String(n) }
    return UInt64(s).map(String.init) ?? s
}

private struct TBReceptacle {
    var key: String
    var p: TBDict
    var number: String { tbSocket(p["receptacle_id_key"]) }
    var upstream: Bool { key.contains("upstream") }
    var status: String { tbText(p["receptacle_status_key"]).trimmingCharacters(in: .whitespacesAndNewlines) }
    var connected: Bool { ["receptacle_connected","device connected","connected","已连接"].contains(status.lowercased()) }
    var idle: Bool {
        ["receptacle_no_devices_connected","receptacle_no_device_connected","no device connected",
         "no devices connected","disconnected","未连接"].contains(status.lowercased())
    }
    var state: String {
        if connected { return "已连接" }
        if idle { return "无雷电或 USB4 设备" }
        return status.isEmpty ? "未报告" : status
    }
    var rawSpeed: String { tbText(p["current_speed_key"] ?? p["speed_key"]).trimmingCharacters(in: .whitespacesAndNewlines) }
    var maximum: Bool { rawSpeed.lowercased().hasPrefix("up to ") || rawSpeed.contains("最高") || rawSpeed.contains("最大") }
    var speed: String { maximum ? rawSpeed.replacingOccurrences(of: "Up to ", with: "最高 ", options: .caseInsensitive) : rawSpeed }
    var negotiated: Bool { connected && !maximum && speed.first?.isNumber == true }
    var badge: String { connected && !speed.isEmpty ? speed : (idle ? "空闲" : state) }
    var group: HWGroup {
        var fields = [HWField("雷电 / USB4", state), HWField("插座编号", number)]
        if maximum { fields.append(HWField("速率上限", speed)) }
        else if negotiated { fields.append(HWField("协商链路速率", speed)) }
        else if idle && !rawSpeed.isEmpty { fields.append(HWField("空闲报告值", rawSpeed + "（未建立链路）")) }
        else if !rawSpeed.isEmpty { fields.append(HWField("系统报告速率", rawSpeed)) }
        fields += tbFields([("link_status_key","链路状态码"), ("micro_version_key","端口微固件")], from: p)
        let index = key.split(separator: "_").compactMap { Int($0) }.first
        let label = upstream ? "上行端口" : (index.map { "端口 \($0)" } ?? "端口")
        return tbGroup(number.isEmpty ? label : (upstream ? "上行端口 " : "物理接口 ") + number, fields)
    }
}
private func tbReceptacles(_ item: TBDict) -> [TBReceptacle] {
    let ports = item.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.compactMap { key -> TBReceptacle? in
        guard let p = item[key] as? TBDict, key.hasPrefix("receptacle_") || p["receptacle_status_key"] != nil else { return nil }
        return TBReceptacle(key: key, p: p)
    }
    if ports.isEmpty && (item["current_speed_key"] != nil || item["receptacle_status_key"] != nil) {
        return [TBReceptacle(key: "port", p: item)]
    }
    return ports
}

private func tbPDO(_ p: TBDict) -> String {
    func scalar(_ key: String, _ unit: String) -> String {
        guard let v = p[key] as? NSNumber else { return "" }
        return String(format: "%.4g", v.doubleValue / 1000) + " " + unit
    }
    return tbJoin(scalar("Voltage (mV)", "V"), scalar("Max Current (mA)", "A"), scalar("Max Power (mW)", "W"))
}
private func tbPower(_ port: TBEntry) -> HWGroup? {
    let sources = port.children.flatMap(\.children).filter { tbText($0.p["PowerSourceName"]) == "USB-PD" }
    var rows: [HWField] = []
    for source in sources {
        if let chosen = source.p["WinningPowerSourceOption"] as? TBDict {
            rows.append(HWField("选定档位上限", tbPDO(chosen)))
        }
        let raw = source.p["PowerSourceOptions"]
        if let options = (raw as? [TBDict]) ?? ((raw as? NSSet)?.allObjects as? [TBDict]) {
            let sorted = options.sorted {
                let a = ($0["Voltage (mV)"] as? Int ?? 0, $0["Max Power (mW)"] as? Int ?? 0)
                let b = ($1["Voltage (mV)"] as? Int ?? 0, $1["Max Power (mW)"] as? Int ?? 0)
                return a < b
            }
            for (i, option) in sorted.enumerated() {
                rows.append(HWField("可用档位 \(i+1)", tbPDO(option)))
            }
        }
    }
    return rows.isEmpty ? nil : tbGroup("USB-PD 供电能力（非实时功耗）", rows)
}

private func tbCable(_ port: TBEntry, cio: TBEntry?) -> HWNode? {
    let components = port.children.flatMap(\.children).filter { $0.name.hasPrefix("SOP") }
    var groups: [HWGroup] = []
    var badge = ""
    var summary = ""
    for node in components.sorted(by: { $0.name > $1.name }) {
        let cable = node.name != "SOP"
        let p = node.p
        let meta = p["Metadata"] as? TBDict ?? [:]
        let kind = tbText(p["Product Type Description"])
        if cable {
            badge = ["Passive Cable":"无源线缆","Active Cable":"有源线缆"][kind] ?? kind
            summary = tbJoin(tbHex(p["Vendor ID"]), tbHex(p["Product ID"]))
        }
        var fields = [HWField("类型", kind), HWField("厂商 ID", tbHex(p["Vendor ID"])),
                      HWField("产品 ID", tbHex(p["Product ID"])), HWField("bcdDevice", tbHex(meta["bcdDevice"])),
                      HWField("PD 规范修订值", tbText(p["Specification Revision"]))]
        if let words = meta["VDOs"] as? [Data] {
            fields += words.enumerated().map { i, word in HWField("VDO \(i+1)（原始字节）", tbText(word)) }
        }
        if !cable { fields.append(HWField("SOP 制造商字符串", tbText(port.p["SOPMfgString"]))) }
        groups.append(tbGroup((cable ? "线缆标识 · " : "对端标识 · ") + node.name, fields))
    }
    if let cio {
        let values = tbFields([("CableGeneration","CableGeneration"),("CableSpeed","CableSpeed"),
                               ("LinkTrainingMode","LinkTrainingMode"), ("LegacyAdapter","旧版转接器")], from: cio.p)
        if !values.isEmpty { groups.append(HWGroup("CIO 报告的原始参数", values)) }
    }
    if let pd = tbPower(port) { groups.insert(pd, at: 0) }
    guard !groups.isEmpty else { return nil }
    let socket = tbSocket(port.p["PortNumber"])
    return HWNode("线缆与 USB-PD", subtitle: tbJoin(socket.isEmpty ? port.name : "接口 " + socket, summary), icon: "cable.connector",
                  badge: badge, groups: groups)
}

private func tbTransport(_ entry: TBEntry) -> HWNode {
    let p = entry.p
    let active = p["Active"] as? Bool
    let tunnel = p["Tunneled"] as? Bool
    let kind = tbText(p["TransportTypeDescription"])
    let name = tbJoin(tbText(p["Product"]), tbText(p["ProductName"]))
    let rate = tbText(p["DataRateDescription"])
    var linkRate = tbText(p["LinkRateDescription"])
    if let lanes = p["LaneCount"] as? Int, !linkRate.isEmpty { linkRate += " × \(lanes)" }
    let badge = active == false ? "未启用" : (rate.isEmpty ? linkRate : rate)
        .replacingOccurrences(of: "Gbps", with: "Gb/s")
        .replacingOccurrences(of: "Mbps", with: "Mb/s")
        .replacingOccurrences(of: " (High Speed)", with: "")
        .replacingOccurrences(of: " (Full Speed)", with: "")
    let fields = tbFields([("Active","已启用"),("Tunneled","经隧道传输"),("TransportDescription","传输路径"),
                           ("GenerationDescription","协议"), ("DataRateDescription","链路速率"),("DataRoleDescription","数据角色"),
                           ("LinkRateDescription","每通道速率"), ("LaneCount","通道数"), ("MaxLaneCount","最大通道数"),
                           ("HPD_StateDescription","热插拔检测"), ("SinkCount","接收端数量"), ("DriverStatusDescription","驱动状态")], from: p)
    var device = tbFields([("Manufacturer","制造商"),("ManufacturerName","制造商代码"),("Product","名称"),
                           ("ProductName","名称"),("SinkDeviceID","接收端标识"),("SinkDeviceOUI","接收端 OUI"),
                           ("SerialNumber","序列号")], from: p)
    device += [HWField("厂商 ID", tbHex(p["Vendor ID"])), HWField("产品 ID", tbHex(p["Product ID"] ?? p["ProductID"])),
               HWField("IOKit 类", entry.driver)]
    return HWNode(name.isEmpty ? entry.name + (tunnel == true ? " 隧道" : "") : name,
                  subtitle: tbJoin(kind, tunnel.map { $0 ? "隧道" : "直接连接" } ?? "", tbText(p["Manufacturer"])),
                  icon: kind == "DisplayPort" ? "display" : (kind == "PCIe" ? "cpu" : "cable.connector"),
                  badge: badge, groups: [tbGroup("连接状态", fields), tbGroup("端点与驱动", device)])
}

private func tbAdapters(_ router: TBEntry) -> HWNode? {
    var groups: [HWGroup] = []
    for port in router.children {
        guard let adapter = port.children.first(where: { $0.driver.contains("Adapter") }) else { continue }
        let p = port.p
        let number = tbText(p["Port Number"])
        let name = tbText(p["Description"])
        let paths = (p["Hop Table"] as? [TBDict])?.count
        var fields = [HWField("适配器类", adapter.driver), HWField("驱动标识", tbText(adapter.p["CFBundleIdentifier"])),
                      HWField("适配器类型码", tbHex(p["Adapter Type"])), HWField("已记录路由项", paths.map(String.init) ?? "")]
        fields += tbFields([("Port Affinity","关联逻辑端口"),("PCI Path","PCI 路径"), ("PCI Device","PCI 设备号"),
                            ("PCI Function","PCI 功能号")], from: p)
        fields += tbFields([("HPD State","热插拔信号"),("DP State","DP 状态码"),("Established DP Lane Count","适配器 DP 通道数"),
                            ("Established DP Link Rate","适配器 DP 速率码"),("Established DP Bandwidth","DP 带宽原始值")], from: adapter.p)
        groups.append(tbGroup("逻辑端口 \(number) · \(name)", fields))
    }
    guard !groups.isEmpty else { return nil }
    return HWNode("路由器内部适配器", subtitle: "逻辑端口及绑定驱动", icon: "cpu",
                  badge: "\(groups.count) 个", groups: groups)
}

private func tbMode(_ item: TBDict) -> String {
    let raw = tbText(item["mode_key"])
    return ["usb_four_v2":"USB4 v2", "usb_four":"USB4", "usb_four_v1":"USB4 v1",
            "thunderbolt_three":"Thunderbolt 3", "thunderbolt_two":"Thunderbolt 2", "thunderbolt":"Thunderbolt"][raw] ?? raw
}
private func tbIdentifier(_ raw: Any?) -> UInt64? {
    let value = tbText(raw).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let numeric = (raw as? NSNumber)?.uint64Value ?? UInt64(value.hasPrefix("0x") ? String(value.dropFirst(2)) : value, radix: 16)
    guard let numeric, numeric != 0, numeric != UInt64.max else { return nil }
    return numeric
}
private func tbUID(_ item: TBDict) -> UInt64? { tbIdentifier(item["switch_uid_key"]) }

private func tbRouterGroup(_ router: TBEntry) -> HWGroup {
    let p = router.p
    var fields = [HWField("交换芯片驱动类", router.driver),
                  HWField("芯片厂商 ID", tbHex(p["Vendor ID"])), HWField("芯片设备 ID", tbHex(p["Device ID"])),
                  HWField("硬件修订 ID", tbHex(p["Revision ID"]))]
    fields += tbFields([("Firmware Version","控制器固件"), ("ROM Version","ROM 版本原值"), ("EEPROM Revision","EEPROM 修订"),
                        ("Depth","级联深度"), ("Router ID","路由器编号"),("Upstream Port Number","上行逻辑端口"),
                        ("Max Port Number","最大逻辑端口号"),("USB Port Map","USB 端口映射（字节）")], from: p)
    return tbGroup("IOKit 路由器", fields)
}

private func tbConnectedItems(_ items: [TBDict], parent: TBEntry?, transports: [TBEntry] = []) -> [HWNode] {
    // Do not join by model or by enumeration order. Each route is local to its parent.
    let routers = parent?.routers ?? []
    var output: [HWNode] = []
    var picked = Set<Int>(), attached = Set<Int>()
    func takeCIO(_ uid: UInt64?) -> TBEntry? {
        guard let uid,
              let i = tbUnique(transports.indices.filter { transports[$0].uid == uid }),
              attached.insert(i).inserted else { return nil }
        return transports[i]
    }
    func route(_ p: TBDict) -> String { tbText(p["route_string_key"] ?? p["Route String"]).lowercased() }
    for item in items {
        let uid = tbUID(item)
        let unique = uid != nil && items.filter({ tbUID($0) == uid }).count == 1
        var index: Int? = unique ? tbUnique(routers.indices.filter { routers[$0].uid == uid }) : nil
        let address = route(item)
        if index == nil, !address.isEmpty, address != "0", items.filter({ route($0) == address }).count == 1 {
            index = tbUnique(routers.indices.filter { i in
                let other = routers[i]
                return route(other.p) == address && (uid == nil || other.uid == nil || other.uid == uid)
            })
        }
        let router = index.flatMap { picked.insert($0).inserted ? routers[$0] : nil }
        let id = unique ? uid : (uid == nil ? router?.uid : nil)
        output.append(tbDevice(item, router: router, cio: takeCIO(id)))
    }
    // A changed attachment during a scan must not produce a second copy of
    // an unmatched profile. Supplement only when all profiled peers matched.
    if picked.count == items.count {
        for i in routers.indices where !picked.contains(i) {
            let r = routers[i]
            let valid = r.uid != nil && routers.filter({ $0.uid == r.uid }).count == 1
            output.append(tbDevice([:], router: r, cio: takeCIO(valid ? r.uid : nil)))
        }
    }
    for i in transports.indices where !attached.contains(i) {
        let transport = transports[i]
        if items.isEmpty, routers.isEmpty, transport.p["Device Model Name"] != nil, transport.p["Active"] as? Bool != false {
            output.append(tbDevice([:], router: nil, cio: transport))
        } else {
            output += transport.children.map(tbTransport)
        }
    }
    return output
}

private func tbDevice(_ item: TBDict, router: TBEntry?, cio: TBEntry?) -> HWNode {
    let p = router?.p ?? [:]
    let vendor = tbText(item["vendor_name_key"] ?? p["Device Vendor Name"] ?? cio?.p["Device Vendor Name"])
    let device = tbText(item["device_name_key"] ?? item["_name"] ?? p["Device Model Name"] ?? cio?.p["Device Model Name"])
    let name = device.lowercased().hasPrefix(vendor.lowercased()) ? device : [vendor, device].filter { !$0.isEmpty }.joined(separator: " ")
    let mode = tbMode(item)
    let recs = tbReceptacles(item)
    let up = tbUnique(recs.filter { $0.upstream })
    var identity = [HWField("制造商",vendor), HWField("设备名称",device), HWField("运行模式",mode),
                    HWField("上行链路速率", up?.negotiated == true ? up?.speed ?? "" : ""),
                    HWField("设备厂商 ID",tbHex(item["vendor_id_key"] ?? p["Device Vendor ID"])),
                    HWField("设备型号 ID",tbHex(item["device_id_key"] ?? p["Device Model ID"])),
                    HWField("设备修订版",tbHex(item["device_revision_key"] ?? p["Device Model Revision"]))]
    identity += tbFields([("switch_version_key","设备固件"), ("route_string_key","路由地址"), ("switch_uid_key","交换机 UID")], from: item)
    if item.isEmpty { identity.append(HWField("数据来源", "IORegistry · 系统报告未返回对应的设备详情")) }
    if let cio {
        if let number = cio.p["ParentBuiltInPortNumber"] {
            identity.append(HWField("主机接口", "USB-C 接口 " + tbSocket(number)))
        }
        identity += tbFields([("AsymmetricModeSupported","支持非对称链路"),("TunneledTransportsProvisioned","已配置隧道"),
                              ("DriverStatusDescription","驱动状态")], from: cio.p)
    }
    var groups = [tbGroup("设备与链路",identity)]
    if let router { groups.append(tbRouterGroup(router)) }
    groups += recs.filter(\.upstream).map(\.group) + recs.filter { !$0.upstream }.map(\.group)
    var children = tbConnectedItems(item["_items"] as? [TBDict] ?? [], parent: router)
    children += cio?.children.map(tbTransport) ?? []
    if let router, let adapters = tbAdapters(router) { children.append(adapters) }
    let label = router?.driver.replacingOccurrences(of: "IOThunderboltSwitch", with: "") ?? ""
    let generic = tbUnique(recs).flatMap { $0.key == "port" && $0.connected ? $0.badge : nil }
    return HWNode(name.isEmpty ? "雷电外设" : name, subtitle: tbJoin(mode, label.isEmpty ? vendor : label + " 驱动"),
                  icon: "externaldrive.connected.to.line.below", badge: up?.badge ?? generic ?? mode, groups: groups, children: children)
}

private struct TBHostRecord {
    var item: TBDict = [:]
    var controller: TBEntry? = nil
    var root: TBEntry? = nil
    var standalone = false
    var sockets: [String] {
        let report = tbReceptacles(item).map(\.number)
        let registry = root?.sockets.map { tbSocket($0.p["Socket ID"]) } ?? []
        var seen = Set<String>()
        return (report + registry).filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    var domain: String {
        let local = controller?.children.first { $0.p["Domain UUID"] != nil }
        return tbText(item["domain_uuid_key"] ?? local?.p["Domain UUID"]).lowercased()
    }
}

private func tbHost(_ host: TBHostRecord, assigned: [TBEntry]) -> HWNode {
    let item = host.item, root = host.root, controller = host.controller
    let recs = tbReceptacles(item)
    let active = recs.filter(\.connected)
    let sockets = host.standalone ? assigned.map { tbSocket($0.p["PortNumber"]) }.filter { !$0.isEmpty } : host.sockets
    let hasDirect = assigned.contains { $0.p["ConnectionActive"] as? Bool == true }
    let bus = tbText(item["_name"])
    let busIndex = bus.split(separator: "_").last.flatMap { Int($0) }
    let busTitle = host.standalone ? "未关联雷电总线" :
        (busIndex.map { "雷电 / USB4 总线 \($0)" } ?? (bus.isEmpty ? "雷电控制器" : bus))
    var groups: [HWGroup] = []
    let items = item["_items"] as? [TBDict] ?? []
    var desc = [HWField("总线",busTitle), HWField("制造商",tbText(item["vendor_name_key"] ?? root?.p["Device Vendor Name"])),
                HWField("控制器类",controller?.driver ?? ""), HWField("硬件抽象层",controller?.parents.last?.driver ?? ""),
                HWField("主机接口",controller?.parents.first?.driver ?? ""),
                HWField("驱动标识",tbText(controller?.parents.compactMap { $0.p["CFBundleIdentifier"] }.first))]
    for port in assigned {
        let id = tbSocket(port.p["PortNumber"])
        let reported = tbText(port.p["PortDescription"])
        let label = id.isEmpty ? port.name : port.name + "@" + id
        desc.append(HWField("物理接口标识", reported.isEmpty ? label : reported))
    }
    if host.standalone {
        desc.append(HWField("说明", "USB-C 端口数据来自 IORegistry。系统没有提供可唯一关联的雷电总线，端口能力以实际报告为准。"))
    } else if item.isEmpty {
        desc.append(HWField("说明", "系统报告未提供对应总线，以下为 IORegistry 读数。"))
    }
    desc += tbFields([("route_string_key","路由地址"), ("switch_uid_key","交换机 UID"), ("domain_uuid_key","域 UUID")], from: item)
    if let local = controller?.children.first(where: { $0.driver == "IOThunderboltLocalNode" }) {
        let devices = local.children.flatMap(\.children).flatMap(\.children).filter { $0.driver.contains("EthernetInterface") }
        desc += devices.map { HWField("雷电网络接口", $0.name) }
    }
    groups += recs.map(\.group)
    groups.append(tbGroup("主机控制器", desc))
    if let root { groups.append(tbRouterGroup(root)) }
    var children = tbConnectedItems(items, parent: root, transports: assigned.flatMap(\.children).filter { $0.name == "CIO" })
    for port in assigned {
        let p = port.p
        let id = tbText(p["PortNumber"])
        var fields = tbFields([("ConnectionActive","存在活动连接"),("TransportsActive","已启用传输"),
                               ("TransportsSupported","支持的传输"),("FeaturesSupported","支持的功能"),
                               ("PlugOrientation","插头方向码"),("Plug Event Count","插入事件计数"),
                               ("Overcurrent Count","过流事件计数"),("CFBundleIdentifier","控制驱动")], from: p)
        fields.append(HWField("接口类", port.driver))
        if let pd = tbPower(port), let chosen = pd.fields.first(where: { $0.name == "选定档位上限" }) {
            fields.insert(HWField("PD 选定档位上限", chosen.value), at: 1)
        }
        groups.append(tbGroup("USB-C 接口 \(id)", fields))
        let direct = port.children.filter {
            $0.name != "CIO" && $0.name != "CC" && $0.driver.hasPrefix("IOPortTransportState")
        }
        children += direct.map(tbTransport)
        if let cable = tbCable(port, cio: port.children.first(where: { $0.name == "CIO" })) { children.append(cable) }
    }
    if let root, let adapters = tbAdapters(root) { children.append(adapters) }
    let title = sockets.isEmpty ? (host.standalone ? "USB-C 接口" : busTitle) : "USB-C 接口 " + sockets.joined(separator: "、")
    let maximum = tbUnique(recs).flatMap { $0.maximum ? $0.speed : nil } ?? ""
    let subtitle = sockets.isEmpty && !host.standalone ? tbText(item["vendor_name_key"]) : tbJoin(busTitle, maximum)
    let badge: String
    if active.count > 1 { badge = "\(active.count) 条链路" }
    else if let first = active.first { badge = first.badge }
    else if hasDirect { badge = "USB-C 已连接" }
    else if !items.isEmpty || root?.routers.isEmpty == false { badge = "已枚举设备" }
    else if !recs.isEmpty && recs.allSatisfy(\.idle) { badge = "空闲" }
    else if !assigned.isEmpty && assigned.allSatisfy({ $0.p["ConnectionActive"] as? Bool == false }) { badge = "空闲" }
    else { badge = "未报告" }
    return HWNode(title, subtitle: subtitle, icon: host.standalone ? "cable.connector" : "bolt.horizontal.circle",
                  badge: badge, groups: groups, children: children)
}

private func tbTopology(_ items: [TBDict], _ controllers: [TBEntry], _ ports: [TBEntry]) -> [HWNode] {
    // One controller can expose multiple roots, one root can have multiple receptacles.
    // In older or incomplete reports unique domain IDs and actual socket numbers
    // can still establish a match. Never treat a bus index as a connector number.
    let inventory = controllers.flatMap { controller -> [TBHostRecord] in
        let roots = controller.routers
        if roots.isEmpty { return [TBHostRecord(controller: controller)] }
        return roots.map { TBHostRecord(controller: controller, root: $0) }
    }
    let reported = items.map { TBHostRecord(item: $0) }
    var picked = Set<Int>(), hosts = [TBHostRecord]()
    for host in reported {
        let uid = tbUID(host.item)
        let domain = host.domain
        let sockets = Set(host.sockets)
        let candidates = inventory.indices.filter { i in
            if let a = uid, let b = inventory[i].root?.uid, a != b { return false }
            if !domain.isEmpty && !inventory[i].domain.isEmpty && domain != inventory[i].domain { return false }
            return true
        }
        var match: Int?
        if let uid, reported.filter({ tbUID($0.item) == uid }).count == 1 {
            match = tbUnique(candidates.filter { inventory[$0].root?.uid == uid })
        }
        if match == nil, !domain.isEmpty, reported.filter({ $0.domain == domain }).count == 1 {
            match = tbUnique(candidates.filter { inventory[$0].domain == domain })
        }
        if match == nil && !sockets.isEmpty && reported.filter({ !sockets.isDisjoint(with: $0.sockets) }).count == 1 {
            match = tbUnique(candidates.filter { !sockets.isDisjoint(with: inventory[$0].sockets) })
        }
        var merged = host
        if let match, picked.insert(match).inserted {
            merged.controller = inventory[match].controller
            merged.root = inventory[match].root
        }
        hosts.append(merged)
    }
    let known = Set(hosts.flatMap(\.sockets))
    for i in inventory.indices where !picked.contains(i) {
        let sockets = inventory[i].sockets
        if reported.isEmpty || picked.count == reported.count ||
            (!sockets.isEmpty && !known.isEmpty && known.isDisjoint(with: sockets) && hosts.allSatisfy({ !$0.sockets.isEmpty })) {
            hosts.append(inventory[i])
        }
    }
    var assignments = [[TBEntry]](repeating: [], count: hosts.count)
    var unassigned = [TBEntry]()
    for port in ports {
        let number = tbSocket(port.p["PortNumber"])
        let matches = hosts.indices.filter { hosts[$0].sockets.contains(number) }
        if let i = tbUnique(matches) {
            assignments[i].append(port)
        } else {
            unassigned.append(port)
        }
    }
    var nodes = hosts.indices.map { tbHost(hosts[$0], assigned: assignments[$0]) }
    // Some Macs also expose plain USB-C ports without a Thunderbolt controller.
    nodes += unassigned.map { tbHost(TBHostRecord(standalone: true), assigned: [$0]) }
    return nodes
}

func collectThunderbolt() -> [HWNode] {
    let items = profiler("SPThunderboltDataType")
    let controllers = TBEntry.matching(IOServiceMatching("IOThunderboltController"), depth: 32)
    let ports = TBEntry.matching(IOServiceNameMatching("Port-USB-C"), depth: 6)
    return tbTopology(items, controllers, ports)
}
