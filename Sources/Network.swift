// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation
import IOKit
import SystemConfiguration

private typealias NetDict = [String: Any]

private func netString(_ item: Any?) -> String? {
    if let v = item as? String, !v.isEmpty { return v }
    if let v = item as? NSNumber { return v.stringValue }
    if let data = item as? Data, data.count <= 512,
       let v = String(bytes: data.prefix { $0 != 0 }, encoding: .utf8),
       !v.isEmpty, v.rangeOfCharacter(from: .controlCharacters) == nil { return v }
    return nil
}

private func netSpeed(_ bps: Double) -> String {
    for (scale, unit) in [(1e9, "Gb/s"), (1e6, "Mb/s"), (1e3, "kb/s")] where bps >= scale {
        return String(format: "%.4g %@", bps / scale, unit)
    }
    return String(format: "%.0f b/s", bps)
}

private func netOutput(_ path: String, _ args: [String]) -> [String] {
    guard let data = runCommand(path, args, timeout: 5) else { return [] }
    return String(decoding: data, as: UTF8.self).components(separatedBy: .newlines)
}

private struct NetConfig {
    var port = "", type = "", status = "", media = "", flags = "", mtu = "", mac = "", features = ""
    var members = [String](), supported = [String](), addresses = [String]()

    // Parse only the active medium. Supported modes may be generic to a driver.
    var ethernetRate: Double? {
        let part = media.split(separator: "(").last?.lowercased() ?? ""
        guard let base = part.range(of: "base"), base.lowerBound > part.startIndex else { return nil }
        let token = part[..<base.lowerBound].trimmingCharacters(in: .whitespaces)
        let isGbit = token.hasSuffix("g")
        guard let value = Double(isGbit ? String(token.dropLast()) : token), value.isFinite, value > 0 else { return nil }
        return value * (isGbit ? 1e9 : 1e6)
    }
}

private func netConfigs() -> [String: NetConfig] {
    var result = [String: NetConfig]()
    for port in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
        guard let name = SCNetworkInterfaceGetBSDName(port) as String? else { continue }
        result[name] = NetConfig(port: SCNetworkInterfaceGetLocalizedDisplayName(port) as String? ?? "",
                                 type: SCNetworkInterfaceGetInterfaceType(port) as String? ?? "")
    }
    var current = ""
    let media = netOutput("/sbin/ifconfig", ["-a", "-m"])
    let lines = media.isEmpty ? netOutput("/sbin/ifconfig", ["-a"]) : media
    for line in lines where !line.isEmpty {
        let p = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if let first = p.first, first.hasPrefix("capabilities=") {
            result[current]?.features = String(first.dropFirst("capabilities=".count))
            continue
        }
        guard p.count >= 2 else { continue }
        if line.first?.isWhitespace == false, p[0].hasSuffix(":"), p[1].hasPrefix("flags=") {
            current = String(p[0].dropLast())
            result[current, default: NetConfig()].flags = String(p[1].dropFirst(6))
            if let i = p.firstIndex(of: "mtu"), p.indices.contains(i+1) { result[current]?.mtu = p[i+1] }
            continue
        }
        guard !current.isEmpty else { continue }
        switch p[0] {
        case "status:": result[current]?.status = p[1]
        case "media:": result[current]?.media = p.dropFirst().joined(separator: " ")
        case "media": result[current]?.supported.append(p.dropFirst().joined(separator: " "))
        case "member:": result[current]?.members.append(p[1])
        case "ether": result[current]?.mac = p[1]
        case "inet", "inet6": result[current]?.addresses.append(p[1])
        default: break
        }
    }
    return result
}

// Follow the actual IOService provider chain for each BSD interface. Matching via the
// interface avoids attributing another adapter's USB parent when two IDs are identical.
private struct NetHardware {
    var controller: NetDict = [:], usb: NetDict = [:], pci: NetDict = [:], wireless: NetDict = [:]
    var chain = [String](), bundles = [String](), pciName = ""
    var builtIn: Bool?
    var wifi: Bool {
        chain.contains { $0.localizedCaseInsensitiveContains("80211") || $0.localizedCaseInsensitiveContains("WLAN") }
    }
    var thunderbolt: Bool { chain.contains("AppleThunderboltIPPort") || controller["IOModel"] as? String == "ThunderboltIP" }
    var usbDeviceMode: Bool { chain.contains("IOUSBDeviceInterface") || chain.contains(where: { $0.hasPrefix("AppleUSBDeviceNCM") }) }
}

private func netHardware() -> [String: NetHardware] {
    var result = [String: NetHardware]()
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(mach_port_t(0), IOServiceMatching("IONetworkInterface"), &iterator) == KERN_SUCCESS else { return result }
    defer { IOObjectRelease(iterator) }
    while true {
        var object = IOIteratorNext(iterator)
        guard object != 0 else { break }
        defer { IOObjectRelease(object) }
        guard let bsd = IORegistryEntryCreateCFProperty(object, "BSD Name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String else { continue }
        var hw = NetHardware()
        hw.builtIn = IORegistryEntryCreateCFProperty(object, "IOBuiltin" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
        for depth in 0..<10 {
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(object, kIOServicePlane, &parent) == KERN_SUCCESS else { break }
            IOObjectRelease(object)
            object = parent
            var cname = [CChar](repeating: 0, count: 128)
            guard IOObjectGetClass(object, &cname) == KERN_SUCCESS else { break }
            let type = String(cString: cname)
            var dict: Unmanaged<CFMutableDictionary>?
            IORegistryEntryCreateCFProperties(object, &dict, kCFAllocatorDefault, 0)
            let data = dict?.takeRetainedValue() as? NetDict ?? [:]
            if depth == 0 { hw.controller = data }
            hw.chain.append(data["IOUserClass"] as? String ?? type)
            if let bundle = data["CFBundleIdentifier"] as? String, !hw.bundles.contains(bundle) { hw.bundles.append(bundle) }
            if let criteria = data["AirshipDeviceCriteria"] as? NetDict { hw.wireless = criteria }
            if ["IOUSBHostDevice", "IOUSBDevice"].contains(type) || IOObjectConformsTo(object, "IOUSBHostDevice") != 0 { hw.usb = data; break }
            if type == "IOPCIDevice" || IOObjectConformsTo(object, "IOPCIDevice") != 0 {
                hw.pci = data
                var name = [CChar](repeating: 0, count: 128)
                if IORegistryEntryGetName(object, &name) == KERN_SUCCESS { hw.pciName = String(cString: name) }
                break
            }
            if ["IOThunderboltLocalNode", "IOUSBDeviceInterface", "IOPlatformExpertDevice", "AppleARMIODevice"].contains(type) { break }
        }
        result[bsd] = hw
    }
    return result
}

private struct NetCounters {
    var numbers: [String: [UInt64]] = [:]
    let time: TimeInterval
    init() {
        let lines = netOutput("/usr/sbin/netstat", ["-ibn"])
        time = ProcessInfo.processInfo.systemUptime
        for line in lines {
            let p = line.split(whereSeparator: { $0.isWhitespace })
            // Address column is absent on some interfaces. The final seven columns
            // are always ipkts, ierrs, ibytes, opkts, oerrs, obytes, collisions.
            guard p.count >= 10, p[2].hasPrefix("<Link#") else { continue }
            let counts = p.suffix(7).compactMap { UInt64($0) }
            if counts.count == 7 { numbers[String(p[0].prefix(while: { $0 != "*" }))] = counts }
        }
    }

    func traffic(_ bsd: String, previous: NetCounters) -> HWGroup? {
        guard let now = numbers[bsd] else { return nil }
        let elapsed = time - previous.time
        var fields = [HWField]()
        if let before = previous.numbers[bsd], elapsed >= 0.2, now[2] >= before[2], now[5] >= before[5] {
            fields.append(HWField("平均接收", netSpeed(8 * Double(now[2] - before[2]) / elapsed)))
            fields.append(HWField("平均发送", netSpeed(8 * Double(now[5] - before[5]) / elapsed)))
            fields.append(HWField("采样时长", String(format: "%.2f 秒 · 刷新时采样，仅统计已有流量", elapsed)))
        }
        fields += [HWField("累计接收", "\(now[2]) B · \(now[0]) 包"),
                   HWField("累计发送", "\(now[5]) B · \(now[3]) 包"),
                   HWField("收 / 发错误", "\(now[1]) / \(now[4])")]
        return HWGroup("接口流量 · netstat", fields)
    }
}

private func netWiFiGroups(_ radio: NetDict, _ software: NetDict) -> [HWGroup] {
    var result = [HWGroup]()
    func add(_ title: String, _ values: NetDict, _ fields: [(String, String)]) {
        let list: [HWField] = fields.compactMap { label, key in
            guard let text = netString(values["spairport_" + key]) else { return nil }
            let pretty = ["spairport_caps_supported": "支持", "spairport_caps_not_supported": "不支持"][text] ?? text
            return HWField(label, pretty)
        }
        if !list.isEmpty { result.append(HWGroup(title, list)) }
    }
    if let link = radio["spairport_current_network_information"] as? NetDict {
        add("当前 Wi-Fi 连接", link, [("无线协议", "network_phymode"), ("信道与带宽", "network_channel"),
                               ("调制编码 MCS", "network_mcs"), ("信号 / 噪声", "signal_noise"), ("空间流 NSS", "network_nss")])
    }
    add("无线网卡", radio, [("支持协议", "supported_phymodes"), ("芯片信息", "wireless_card_type"),
                       ("固件版本", "wireless_firmware_version"), ("区域代码", "wireless_country_code"),
                       ("隔空投送", "caps_airdrop"), ("自动解锁", "caps_autounlock"), ("无线唤醒", "caps_wow")])
    if let channels = radio["spairport_supported_channels"] as? [String], !channels.isEmpty {
        var bands: [String: [String]] = [:]
        for item in channels {
            let parts = item.components(separatedBy: " (")
            let band = parts.count == 2 ? parts[1].replacingOccurrences(of: ")", with: "") : "可用信道"
            bands[band, default: []].append(parts[0])
        }
        result.append(HWGroup("支持的信道", bands.keys.sorted().map { HWField($0, bands[$0, default: []].joined(separator: ", ")) }))
    }
    add("无线组件", software, [("CoreWLAN", "corewlan_version"), ("CoreWLANKit", "corewlankit_version"),
                          ("IO80211Family", "family_version"), ("无线诊断", "diagnostics_version")])
    return result
}

private func netDeviceFields(_ hw: NetHardware, _ ethernet: NetDict) -> [HWField] {
    var fields = [HWField]()
    func add(_ title: String, _ value: Any?) {
        if let text = netString(value) { fields.append(HWField(title, text)) }
    }
    func usbID(_ key: String, _ fallback: String) -> String? {
        guard let number = (hw.usb[key] ?? hw.controller[key]) as? NSNumber else {
            return netString(ethernet[fallback])?.lowercased()
        }
        return String(format: "0x%04x", number.intValue)
    }
    add("制造商", hw.usb["USB Vendor Name"] ?? ethernet["spethernet_vendor_name"] ?? hw.controller["IOVendor"])
    add("产品", ethernet["spethernet_product_name"] ?? hw.usb["USB Product Name"] ?? ethernet["_name"])
    if let builtIn = hw.builtIn { add("内建接口标记", builtIn ? "是" : "否") }
    add("控制器型号", hw.controller["IOModel"])
    let chipID = hw.controller["ChipID"] ?? hw.controller["Chip ID"]
    if let bytes = chipID as? Data {
        let raw = bytes.prefix(64).map { String(format: "%02X", $0) }.joined(separator: " ")
        add("芯片标识原始字节", raw + (bytes.count > 64 ? " …" : ""))
    } else {
        add("芯片标识", chipID)
    }
    add("控制器固件", hw.controller["FirmwareVersion"] ?? hw.controller["Firmware Version"])
    if !hw.usb.isEmpty || ethernet["spethernet_bus"] as? String == "spethernet_usb_device" {
        let vid = usbID("idVendor", "spethernet_vendor-id")
        let pid = usbID("idProduct", "spethernet_product-id")
        add("USB 厂商 ID", vid)
        fields += HardwareVendors.fields(.usb, id: vid, label: "USB VID 持有者")
        add("USB 产品 ID", pid)
        if let location = (hw.usb["locationID"] ?? hw.controller["locationID"]) as? NSNumber { add("USB 位置 ID", String(format: "0x%08X", location.uint32Value)) }
        if let speed = ((hw.usb["UsbLinkSpeed"] ?? hw.usb["USBLinkSpeed"]) as? NSNumber)?.doubleValue, speed > 0 {
            add("USB 总线链路", netSpeed(speed))
        } else { add("USB 速率级别", ethernet["spethernet_usb_device_speed"]) }
        if let rev = hw.usb["bcdDevice"] as? NSNumber { add("USB 设备版本", String(format: "%x.%02x", rev.intValue >> 8, rev.intValue & 255)) }
    }
    add("芯片代号", hw.wireless["Chipset"])
    add("平台", hw.wireless["Category"])
    add("PCI 设备名", hw.pciName)
    add("PCI 型号", hw.pci["model"])
    fields += HardwareVendors.fields(.pci, id: hw.pci["vendor-id"], label: "PCI 厂商 ID 持有者")
    add("PCI 位置", hw.pci["pcidebug"])
    for (label, key) in [("PCI 厂商 ID", "vendor-id"), ("PCI 设备 ID", "device-id"), ("PCI 修订号", "revision-id")] {
        if let data = hw.pci[key] as? Data, data.count >= 2 {
            add(label, String(format: "0x%04X", Int(data[0]) | Int(data[1]) << 8))
        } else if let number = hw.pci[key] as? NSNumber {
            add(label, String(format: "0x%04X", number.uint32Value))
        }
    }
    for (label, key) in [("PCIe 当前链路", "IOPCIExpressLinkStatus"), ("PCIe 链路能力", "IOPCIExpressLinkCapabilities")] {
        guard let raw = (hw.pci[key] as? NSNumber)?.intValue else { continue }
        let gen = raw & 15, lanes = (raw >> 4) & 63
        let rates = ["", "2.5", "5", "8", "16", "32", "64", "128"]
        if gen > 0, gen < rates.count, lanes > 0 { add(label, "Gen \(gen) · \(rates[gen]) GT/s × \(lanes)") }
    }
    add("控制器版本", hw.controller["IORevision"])
    add("端口位置", hw.controller["IOLocation"])
    if let avb = netString(ethernet["spethernet_avb_support"]) { add("AVB 支持", ["Yes": "是", "No": "否"][avb] ?? avb) }
    return fields
}

// Match profiler records by their BSD identifier. Some versions vary the case
// of the key; use a display label only when it identifies exactly one port.
private func netIndex(_ records: [NetDict], configs: [String: NetConfig], wireless: Bool) -> [String: NetDict] {
    var result = [String: NetDict]()
    for record in records {
        let explicit = record.first { key, _ in
            let name = key.lowercased().replacingOccurrences(of: "_", with: "")
            return name.hasSuffix("bsddevicename") || name.hasSuffix("bsdname")
        }?.value as? String
        let title = record["_name"] as? String ?? ""
        let ports = configs.filter { !$0.value.port.isEmpty && $0.value.port == title }
        if let bsd = explicit, !bsd.isEmpty { result[bsd] = record }
        else if configs[title] != nil { result[title] = record }
        else if ports.count == 1, let bsd = ports.keys.first { result[bsd] = record }
        else if wireless, !title.isEmpty { result[title] = record }
    }
    return result
}

func collectNetwork() -> [HWNode] {
    let start = NetCounters()
    let air = profiler("SPAirPortDataType", timeout: 12)
    let radioRecords = air.flatMap { $0["spairport_airport_interfaces"] as? [NetDict] ?? [] }
    let software = air.compactMap { $0["spairport_software_information"] as? NetDict }.first ?? [:]
    let portRecords = profiler("SPEthernetDataType", timeout: 8)
    let configs = netConfigs()
    let radios = netIndex(radioRecords, configs: configs, wireless: true)
    let ports = netIndex(portRecords, configs: configs, wireless: false)
    let hardware = netHardware()
    let end = NetCounters()
    let all = Set(configs.keys).union(hardware.keys).union(radios.keys).union(ports.keys)
    var roots = [(priority: Int, bsd: String, node: HWNode)](), auxiliary = [HWNode](), deviceMode = [HWNode]()
    var children = [String: HWNode]()
    let bridgeMembers = Set(configs.values.flatMap(\.members))
    for bsd in all.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
        let config = configs[bsd] ?? NetConfig()
        let hw = hardware[bsd] ?? NetHardware()
        let ethernet = ports[bsd] ?? [:]
        let radio = radios[bsd] ?? [:]
        let wifi = !radio.isEmpty || config.type == "IEEE80211" || hw.wifi
        let bridge = !config.members.isEmpty || config.type == "Bridge"
        let tb = !bridge && hw.thunderbolt
        let ioStatus = (hw.controller["IOLinkStatus"] as? NSNumber)?.intValue ?? 0
        let radioStatus = radio["spairport_status_information"] as? String
        let active = config.status == "active" || (config.status.isEmpty && (radioStatus == "spairport_status_connected" || ioStatus & 3 == 3))
        let inactive = config.status == "inactive" || radioStatus == "spairport_status_inactive" || ioStatus & 3 == 1
        let state = active ? "已连接" : (inactive ? "未连接" : (config.flags.contains("UP") ? "已启用" : "状态未知"))
        let auxiliaryWiFi = ["awdl", "llw", "ap", "nan"].contains { bsd.hasPrefix($0) }
        let extra = config.port.isEmpty && hw.chain.isEmpty && ethernet.isEmpty && !bridge && (!wifi || auxiliaryWiFi)
        let kind = wifi ? "Wi-Fi" : (bridge ? "网络桥接" : (tb ? "雷电网络" : (hw.usbDeviceMode ? "USB 设备模式" : (extra ? "系统接口" : "以太网"))))
        let title = !config.port.isEmpty ? config.port : (netString(ethernet["_name"]) ?? (extra && !wifi ? bsd : "\(kind) · \(bsd)"))
        var details = [HWField("BSD 接口", bsd), HWField("链路状态", state)]
        let current = radio["spairport_current_network_information"] as? NetDict
        let rate = netString(current?["spairport_network_rate"]).flatMap(Double.init)
        let ioRate = (hw.controller["IOLinkSpeed"] as? NSNumber)?.doubleValue ?? 0
        var badge = state
        if wifi {
            if active, let rate, rate.isFinite, rate > 0 {
                badge = netSpeed(rate * 1e6)
                details.append(HWField("发送 PHY 速率", badge + " · 随无线环境变化"))
            } else if active { details.append(HWField("发送 PHY 速率", "系统未报告")) }
        } else if tb {
            if ioRate > 0 { details.append(HWField("雷电 IP 标称速率", netSpeed(ioRate) + " · 物理链路见雷电拓扑")) }
        } else if active, !bridge, let speed = config.ethernetRate ?? (ioRate > 0 ? ioRate : nil) {
            badge = netSpeed(speed)
            details.append(HWField("当前协商速率", badge))
            if config.media.contains("full-duplex") { details.append(HWField("双工模式", "全双工")) }
            if config.media.contains("half-duplex") { details.append(HWField("双工模式", "半双工")) }
            if ioRate > 0, speed != ioRate { details.append(HWField("控制器 IOLinkSpeed", netSpeed(ioRate))) }
        }
        if !config.members.isEmpty { details.append(HWField("桥接成员", config.members.joined(separator: "、"))) }
        if !config.media.isEmpty { details.append(HWField("介质状态", config.media)) }
        if !config.mtu.isEmpty { details.append(HWField("MTU", config.mtu + " B")) }
        if !config.mac.isEmpty { details.append(HWField("当前 MAC 地址", config.mac, sensitive: true)) }
        if !config.addresses.isEmpty { details.append(HWField("IP 地址", config.addresses.joined(separator: "\n"), sensitive: true)) }
        var groups = [HWGroup(kind + " · " + bsd, details)]
        if wifi { groups += netWiFiGroups(radio, software) }
        let device = netDeviceFields(hw, ethernet)
        if !device.isEmpty { groups.append(HWGroup("设备与总线", device)) }
        if let usage = end.traffic(bsd, previous: start) { groups.append(usage) }
        var drivers = [HWField]()
        if !hw.chain.isEmpty { drivers.append(HWField("控制器路径", hw.chain.reversed().joined(separator: " → "))) }
        var bundles = hw.bundles
        if let driver = netString(ethernet["spethernet_driver"]), !bundles.contains(driver) { bundles.insert(driver, at: 0) }
        // Inventory resolves bundle versions for all sections from the same package index.
        for (index, id) in bundles.enumerated() { drivers.append(HWField("驱动组件 \(index+1)", id)) }
        let modes = config.supported.filter { !["none", "autoselect"].contains($0) }
        if !modes.isEmpty {
            drivers.append(HWField("驱动可选模式", modes.joined(separator: "\n")))
            drivers.append(HWField("模式说明", "通用驱动可能列出超出硬件规格的模式。当前链路以协商结果为准。"))
        }
        if !config.features.isEmpty { drivers.append(HWField("接口能力", config.features)) }
        if !config.flags.isEmpty { drivers.append(HWField("接口标志", config.flags)) }
        if !drivers.isEmpty { groups.append(HWGroup("驱动与接口能力", drivers)) }
        let symbol = wifi ? "wifi" : (bridge ? "point.3.connected.trianglepath.dotted" : (tb ? "bolt.horizontal" : "network"))
        let subtitle = extra ? kind : "\(bsd) · \(kind)"
        let node = HWNode(title, subtitle: subtitle, icon: symbol, badge: badge, groups: groups)
        if bridgeMembers.contains(bsd), !bridge { children[bsd] = node }
        else if hw.usbDeviceMode { deviceMode.append(node) }
        else if extra { auxiliary.append(node) }
        else { roots.append((active ? 0 : (bridge ? 2 : 1), bsd, node)) }
    }
    var result = roots.sorted { $0.priority < $1.priority }.map { item -> HWNode in
        var node = item.node
        node.children = configs[item.bsd]?.members.compactMap { children[$0] } ?? []
        return node
    }
    if !deviceMode.isEmpty {
        result.append(HWNode("USB 设备模式", subtitle: "Mac 作为 USB 设备时使用的网络接口", icon: "cable.connector",
                             badge: "\(deviceMode.count)", groups: [HWGroup("设备模式", [HWField("接口", "系统内建 NCM 与辅助接口，独立于外接 USB 网卡。")])], children: deviceMode))
    }
    if !auxiliary.isEmpty {
        result.append(HWNode("系统与虚拟接口", subtitle: "回环、无线辅助与隧道等", icon: "network",
                             badge: "\(auxiliary.count)", groups: [HWGroup("接口来源", [HWField("系统查询", "ifconfig · 状态表示接口是否启用，流量按接口分别累计。")])], children: auxiliary))
    }
    return result
}
