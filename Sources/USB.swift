// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

// IOUSB is the topology authority. IOService adds the host ports, interface
// drivers and alternate-mode information. Nothing opens or configures a device.
import Foundation
import IOKit

private typealias USBProps = [String: Any]

private extension Dictionary where Key == String, Value == Any {
    func usbNumber(_ key: String) -> Int? {
        if let n = self[key] as? NSNumber { return n.intValue }
        if let data = self[key] as? Data, !data.isEmpty, data.count <= 4 {
            return data.reversed().reduce(0) { ($0 << 8) | Int($1) }
        }
        guard let text = self[key] as? String else { return nil }
        if text.hasPrefix("0x") { return Int(text.dropFirst(2), radix: 16) }
        return Int(text)
    }
    func usbString(_ keys: String...) -> String? {
        for k in keys {
            if let text = self[k] as? String, !text.isEmpty { return String(text.prefix(512)) }
            if let n = self[k] as? NSNumber { return n.stringValue }
        }
        return nil
    }
}

private func usbHex(_ number: Int, _ width: Int = 4) -> String {
    "0x" + String(format: "%0*llX", Int32(width), UInt64(truncatingIfNeeded: number))
}

private func usbSpeed(_ bps: Int) -> String {
    if bps >= 1_000_000_000 { return String(format: "%.4g Gb/s", Double(bps) / 1e9) }
    if bps >= 1_000_000 { return String(format: "%.4g Mb/s", Double(bps) / 1e6) }
    return String(format: "%.4g kb/s", Double(bps) / 1000)
}

private func usbLink(_ properties: USBProps, _ report: USBProps) -> String? {
    if let bps = properties.usbNumber("UsbLinkSpeed"), bps > 0 { return usbSpeed(bps) }
    if let speed = report.usbString("USBDeviceKeyLinkSpeed") { return speed }
    // IOUSBHostFamilyDefinitions.h and legacy USB.h assign different values
    // to low and full speed. Neither value is the device's bcdUSB capability.
    if let code = properties.usbNumber("USBSpeed") {
        if let speed = [1:"12 Mb/s", 2:"1.5 Mb/s", 3:"480 Mb/s", 4:"5 Gb/s", 5:"10 Gb/s", 6:"20 Gb/s"][code] { return speed }
    }
    if let code = properties.usbNumber("Device Speed") {
        if let speed = [0:"1.5 Mb/s", 1:"12 Mb/s", 2:"480 Mb/s", 3:"5 Gb/s", 4:"10 Gb/s", 5:"20 Gb/s"][code] { return speed }
    }
    if let legacy = report.usbString("device_speed", "speed") {
        let token = legacy.lowercased().filter { $0.isLetter || $0.isNumber }
        return ["lowspeed":"1.5 Mb/s", "fullspeed":"12 Mb/s", "highspeed":"480 Mb/s", "superspeed":"5 Gb/s",
                "superspeedplus":"10 Gb/s", "superspeedplusby2":"20 Gb/s"][token] ?? legacy
    }
    return nil
}

private func usbType(_ code: Int) -> String {
    [0: "由接口定义", 1: "音频", 2: "通信控制", 3: "人机接口 HID", 5: "物理接口",
     6: "图像", 7: "打印机", 8: "大容量存储", 9: "集线器", 10: "CDC 数据",
     11: "智能卡", 13: "内容安全", 14: "视频", 15: "个人医疗设备", 16: "音视频",
     17: "Billboard", 18: "USB Type-C 桥接", 19: "USB 批量显示",
     0xdc: "诊断", 0xe0: "无线控制器", 0xef: "复合功能",
     0xfe: "应用专用", 0xff: "厂商自定义"][code] ?? "其他"
}

private func usbLocation(_ p: USBProps) -> Int? {
    p.usbNumber("locationID") ?? p.usbNumber("USBKeyLocationID") ??
    p.usbNumber("location_id") ?? p.usbString("location_id", "USBKeyLocationID").flatMap {
        $0.split(whereSeparator: { $0.isWhitespace || $0 == "/" }).first
    }.flatMap {
        Int($0.lowercased().replacingOccurrences(of: "0x", with: ""), radix: 16)
    }
}

// Older system_profiler versions append the manufacturer to hexadecimal vendor IDs.
private func usbIdentifier(_ props: USBProps, vendor: Bool) -> Int? {
    let keys = vendor ? ["idVendor", "USBDeviceKeyVendorID", "vendor_id"] :
                        ["idProduct", "USBDeviceKeyProductID", "product_id"]
    for key in keys {
        if let value = props.usbNumber(key), (0...65535).contains(value) { return value }
        if let raw = props.usbString(key)?.lowercased(), raw.hasPrefix("0x"),
           let value = Int(raw.dropFirst(2).prefix(while: { $0.isHexDigit }), radix: 16),
           (0...65535).contains(value) { return value }
    }
    return nil
}

private func usbIDs(_ props: USBProps, _ report: USBProps) -> [HWField] {
    let vid = usbIdentifier(props, vendor: true) ?? usbIdentifier(report, vendor: true)
    let pid = usbIdentifier(props, vendor: false) ?? usbIdentifier(report, vendor: false)
    var rows = [HWField]()
    if let vid, let pid { rows.append(HWField("VID:PID", String(format: "%04x:%04x", vid, pid))) }
    if let vid {
        rows.append(HWField("供应商 ID · VID", usbHex(vid)))
        if let raw = report.usbString("vendor_id"), HardwareVendors.identifier(raw) == vid,
           let opening = raw.firstIndex(of: "("), raw.hasSuffix(")"), raw.distance(from: opening, to: raw.endIndex) > 2 {
            rows.append(HWField("系统报告的 VID 厂商", String(raw[opening...].dropFirst().dropLast())))
        } else {
            rows += HardwareVendors.fields(.usb, id: vid, label: "USB VID 持有者")
        }
    }
    if let pid { rows.append(HWField("产品 ID · PID", usbHex(pid))) }
    return rows
}

private func usbControllerPCI(_ report: USBProps) -> [HWField] {
    var rows = [HWField]()
    for (title, modern, legacy) in [("PCI 厂商 ID", "USBControllerKeyPCIVendorID", "pci_vendor_id"),
                                     ("PCI 设备 ID", "USBControllerKeyPCIDeviceID", "pci_device_id"),
                                     ("PCI 修订", "USBControllerKeyPCIRevisionID", "pci_revision_id")] {
        if let value = report.usbString(modern, legacy) { rows.append(HWField(title, value)) }
    }
    rows += HardwareVendors.fields(.pci, id: report["USBControllerKeyPCIVendorID"] ?? report["pci_vendor_id"], label: "PCI 厂商 ID 持有者")
    return rows
}

private func usbBudget(_ props: USBProps, _ report: USBProps) -> [HWField] {
    var fields = [HWField]()
    if let budget = report.usbString("USBDeviceKeyPowerAllocation") {
        fields.append(HWField("系统分配", budget))
    } else if let ma = props.usbString("UsbPowerSinkAllocation") {
        fields.append(HWField("设备分配电流", ma + " mA"))
    }
    for (key, label) in [("bus_power", "总线可用电流"), ("bus_power_used", "设备所需电流"), ("extra_current_used", "额外工作电流")] {
        if let value = report.usbString(key) { fields.append(HWField(label, Double(value) == nil ? value : value + " mA")) }
    }
    return fields
}

private func usbEntryID(_ entry: io_registry_entry_t) -> UInt64? {
    var id: UInt64 = 0
    guard IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS, id != 0 else { return nil }
    return id
}

private func usbParentID(_ entry: io_registry_entry_t) -> UInt64? {
    var parent: io_registry_entry_t = 0
    guard IORegistryEntryGetParentEntry(entry, "IOService", &parent) == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(parent) }
    return usbEntryID(parent)
}

// The service and its children are only borrowed inside 'body'.
private func usbEachChild(_ entry: io_registry_entry_t, _ plane: String, _ body: (io_registry_entry_t) -> Void) {
    var iterator: io_iterator_t = 0
    guard IORegistryEntryGetChildIterator(entry, plane, &iterator) == KERN_SUCCESS else { return }
    defer { IOObjectRelease(iterator) }
    while true {
        let child = IOIteratorNext(iterator)
        guard child != 0 else { break }
        defer { IOObjectRelease(child) }
        body(child)
    }
}

private func usbProperties(_ entry: io_registry_entry_t) -> USBProps {
    var raw: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(entry, &raw, kCFAllocatorDefault, 0) == KERN_SUCCESS else { return [:] }
    return raw?.takeRetainedValue() as? USBProps ?? [:]
}

private func usbName(_ entry: io_registry_entry_t, getClass: Bool = false) -> String {
    var buffer = [CChar](repeating: 0, count: 128)
    let result = getClass ? IOObjectGetClass(entry, &buffer) : IORegistryEntryGetName(entry, &buffer)
    guard result == KERN_SUCCESS else { return "" }
    return String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

private struct USBServices {
    var interfaces = [USBProps]()
    var ports = [USBProps]()
    var modes = [HWField]()
    var drivers = [HWField]()
    var bindings = [HWField]()
    var power = [HWField]()
    var hardware = [HWField]()
    private var visited = 0

    mutating func addHardware(_ p: USBProps, source: String) {
        // Only explicit chip and firmware properties are evidence of these values.
        // A product ID, USB protocol revision or driver version is not a chip model.
        let descriptors: [(String, [String])] = [
            ("芯片型号", ["Chip Model", "ChipModel", "Chip Name", "ChipName", "Chipset", "chip-model", "chip-name"]),
            ("芯片修订", ["Chip Revision", "ChipRevision", "chip-revision"]),
            ("芯片 ID", ["ChipID", "Chip ID", "chip-id"]),
            ("固件版本", ["Firmware Version", "FirmwareVersion", "USB Firmware Version", "Firmware Revision", "firmware-version"])
        ]
        for (label, keys) in descriptors {
            for key in keys {
                var text = p.usbString(key)
                if text == nil, let bytes = p[key] as? Data, bytes.count <= 256 {
                    if label == "芯片 ID" || label == "芯片修订" {
                        if let n = p.usbNumber(key) { text = usbHex(n) }
                    } else if let raw = String(data: bytes.prefix { $0 != 0 }, encoding: .utf8),
                              raw.rangeOfCharacter(from: .controlCharacters) == nil { text = raw }
                }
                guard let text, !text.isEmpty else { continue }
                let field = HWField(label, text + " · " + source)
                if !hardware.contains(field) { hardware.append(field) }
                break
            }
        }
    }

    mutating func addDriver(_ p: USBProps, _ name: String) {
        guard let bundle = p.usbString("CFBundleIdentifier", "CFBundleIdentifierKernel") else { return }
        let version = driverBundleVersion(bundle).map { "  ·  \($0)" } ?? ""
        let field = HWField(p.usbString("IOClass") ?? name, bundle + version)
        if !drivers.contains(field) { drivers.append(field) }
        if let user = p.usbString("IOUserServerName"), !drivers.contains(where: { $0.value == user }) {
            drivers.append(HWField("DriverKit 服务", user))
        }
    }

    // Never attribute the drivers of another device below a hub to this device.
    mutating func inspect(_ entry: io_registry_entry_t, depth: Int = 0) {
        guard depth < 10 else { return }
        usbEachChild(entry, "IOService") { child in
            guard visited < 256 else { return }
            visited += 1
            let cls = usbName(child, getClass: true)
            guard !cls.hasSuffix("UserClient"), IOObjectConformsTo(child, "IOUSBHostDevice") == 0,
                  IOObjectConformsTo(child, "IOUSBDevice") == 0 else { return }
            var p = usbProperties(child)
            if cls.hasSuffix("Port") && (p["port"] != nil || p["locationID"] != nil || p["UsbIOPort"] != nil) {
                p["usbClass"] = cls
                p["portName"] = usbName(child)
                p["registryID"] = usbEntryID(child)
                ports.append(p)
                return
            }
            if cls == "IOUSBHostInterface" || cls == "IOUSBInterface" {
                interfaces.append(p)
            }
            if let hub = p.usbString("kUSBHubPowerSupply") {
                power.append(HWField("集线器供电预算", hub + " mA"))
            }
            if let bsd = p.usbString("BSD Name"), !bindings.contains(where: { $0.value == bsd }) {
                bindings.append(HWField("BSD 接口", bsd))
            }
            if let v = p.usbString("UsbBillboardVersion") {
                modes.append(HWField("Billboard 版本", v))
                if let list = p["UsbBillboardSupportedModes"] as? [String] {
                    modes.append(HWField("报告的支持模式", list.joined(separator: " · ")))
                }
                if let v = p.usbString("UsbBillboardCurrentMode") { modes.append(HWField("报告的当前模式", v)) }
                if let v = p.usbString("UsbBillboardPreferredMode") { modes.append(HWField("首选模式", v)) }
            }
            addDriver(p, cls)
            if p["CFBundleIdentifier"] != nil || cls == "IOUSBHostInterface" { addHardware(p, source: cls) }
            if cls != "IOMedia", cls != "IOHIDEventServiceUserClient" {
                inspect(child, depth: depth + 1)
            }
        }
    }
}

private func usbPort(_ port: USBProps) -> String? {
    (port.usbNumber("usb-port-number") ?? port.usbNumber("port")).map { "端口 \($0)" }
}

private func usbPortPath(_ port: USBProps) -> String? {
    port.usbString("UsbIOPort")?.split(separator: "/").last.map(String.init)
}

private func usbControllerTitle(_ report: USBProps, _ p: USBProps) -> String {
    if let name = report.usbString("_name") {
        let legacy = ["USB11Bus":"USB 1.1 总线", "USB20Bus":"USB 2.0 总线", "USB30Bus":"USB 3.0 总线",
                      "USB31Bus":"USB 3.1 总线", "USB32Bus":"USB 3.2 总线", "USB40Bus":"USB 4.0 总线"]
        return legacy[name] ?? name.replacingOccurrences(of: " Bus", with: " 总线")
    }
    if let revision = p.usbString("UsbHostControllerProtocolRevision") { return "USB \(revision) 总线" }
    return "USB 总线"
}

private func usbInterface(_ p: USBProps) -> HWField {
    let num = p.usbString("bInterfaceNumber") ?? "?"
    var pieces = [String]()
    if let type = p.usbNumber("bInterfaceClass") {
        let sub = p.usbNumber("bInterfaceSubClass")
        let proto = p.usbNumber("bInterfaceProtocol")
        let code = [type, sub, proto].map { $0.map { usbHex($0, 2) } ?? "—" }.joined(separator: "/")
        var desc = usbType(type)
        switch (type, sub, proto) {
        case (2, 13, _): desc += " · NCM"
        case (3, 1, 1): desc += " · 键盘"
        case (3, 1, 2): desc += " · 鼠标"
        case (8, 6, 80): desc += " · SCSI BOT"
        case (8, 6, 98): desc += " · UAS"
        default: break
        }
        pieces.append("\(desc)  \(code)")
    }
    if let endpoints = p.usbString("bNumEndpoints") { pieces.append("\(endpoints) 个端点") }
    if let alt = p.usbString("bAlternateSetting"), alt != "0" { pieces.append("备选设置 \(alt)") }
    if let owner = p.usbString("UsbExclusiveOwner") { pieces.append(owner) }
    return HWField("接口 \(num)", pieces.joined(separator: " · "))
}

private struct USBTree {
    let report: [Int: [USBProps]]
    // Location IDs can be reused after hotplug or overlap on separate controllers.
    // Never associate two objects on the basis of a product name or VID/PID alone.
    func matchedReport(_ p: USBProps, controller: Bool) -> USBProps {
        guard let location = usbLocation(p), let matches = report[location] else { return [:] }
        let valid = matches.filter { r in
            guard r["rootBus"] as? Bool == controller else { return false }
            for vendor in [true, false] {
                if let x = usbIdentifier(p,vendor: vendor), let y = usbIdentifier(r,vendor: vendor), x != y { return false }
            }
            if let a = p.usbString("kUSBSerialNumberString","USB Serial Number"),
               let b = r.usbString("USBDeviceKeySerialNumber","serial_num"), a != b { return false }
            return true
        }
        return valid.count == 1 ? valid[0] : [:]
    }

    private func upstreamIndex(_ child: io_registry_entry_t, _ ports: [USBProps]) -> Int? {
        let id = usbParentID(child)
        let location = usbLocation(usbProperties(child))
        if let id, let index = ports.firstIndex(where: { $0["registryID"] as? UInt64 == id }) { return index }
        guard let location else { return nil }
        let indices = ports.indices.filter { usbLocation(ports[$0]) == location }
        return indices.count == 1 ? indices[0] : nil
    }

    func node(_ entry: io_registry_entry_t, parentPath: [String] = [], upstream: USBProps = [:],
              socket: String? = nil, tunneled: Bool = false) -> HWNode {
        let p = usbProperties(entry)
        let controller = parentPath.isEmpty
        let r = matchedReport(p, controller: controller)
        let name = usbName(entry)
        let location = usbLocation(p).map { usbHex($0, 8) }
        var service = USBServices()
        service.addHardware(p, source: controller ? "控制器" : "设备")
        service.addDriver(p, name)
        service.inspect(entry)
        let interfaces = service.interfaces.sorted { ($0.usbNumber("bInterfaceNumber") ?? 0) < ($1.usbNumber("bInterfaceNumber") ?? 0) }
        let types = interfaces.compactMap { $0.usbNumber("bInterfaceClass") }
        let hub = p.usbNumber("bDeviceClass") == 9 || types.contains(9)
        let title: String
        var icon = "cable.connector"
        let port = usbPort(upstream)
        let connector = socket ?? (parentPath.count == 1 ? usbPortPath(upstream) : nil)
        let tunnel = tunneled || (p["UsbTunnel"] as? Bool == true) || (r.usbString("USBDeviceKeyUSB4Tunnel") == "Yes")
        let speed = usbLink(p, r)
        let vendor = p.usbString("kUSBVendorString", "USB Vendor Name") ?? r.usbString("USBDeviceKeyVendorName", "manufacturer")
        var short: [String] = []
        var link = [HWField]()
        var details = [HWField]()
        var power = service.power
        if controller {
            let sockets = Set(service.ports.compactMap(usbPortPath))
            let ioPort = sockets.count == 1 && service.ports.allSatisfy { usbPortPath($0) != nil } ? sockets.first : nil
            if let ioPort { link.append(HWField("物理接口标识", ioPort)) }
            else if !sockets.isEmpty { link.append(HWField("已报告的接口", sockets.sorted().joined(separator: " · "))) }
            title = [usbControllerTitle(r,p), ioPort ?? location].compactMap { $0 }.joined(separator: " · ")
            icon = "point.3.connected.trianglepath.dotted"
            short.append(name)
            link.append(HWField("主控制器", name))
            link += usbControllerPCI(r)
            if let bus = p.usbString("UsbHostControllerProtocolRevision") { link.append(HWField("协议版本", bus)) }
            if let match = p.usbString("IONameMatched") { link.append(HWField("硬件匹配名", match)) }
            if let limit = p.usbString("UsbHostControllerTierLimit") { link.append(HWField("拓扑层级上限", limit)) }
        } else {
            title = p.usbString("kUSBProductString") ?? r.usbString("_name") ?? p.usbString("USB Product Name") ?? name
            if hub { icon = "point.3.connected.trianglepath.dotted" }
            else if types.contains(17) { icon = "cable.connector.horizontal" }
            else if types.contains(10) { icon = "network" }
            else if types.contains(8) { icon = "externaldrive" }
            else if types.contains(3) { icon = "keyboard" }
            else if types.contains(14) { icon = "video" }
            else if types.contains(1) { icon = "speaker.wave.2" }
            if let port { short.append(port) }
            if let vendor { short.append(vendor) }
            if types.contains(17) { short.append("Billboard") }
            else if tunnel { short.append("USB4 隧道") }
            link.append(HWField("USB 链路速率", speed ?? "未报告"))
            if !service.modes.isEmpty || types.contains(17) {
                link.append(HWField("速率范围", "仅此 USB 功能的链路速率。扩展坞的上行带宽请查看雷电与 USB4。"))
            } else if types.contains(10) {
                link.append(HWField("速率范围", "以太网协商速率请在网络页按 BSD 接口查询。"))
            }
            if tunnel { link.append(HWField("传输路径", "USB4 隧道")) }
            if let connector { link.append(HWField("主机接口", connector)) }
            if let port { link.append(HWField("上游端口", port + (upstream.usbString("portName").map { " · " + $0 } ?? ""))) }
            if let vendor { details.append(HWField("设备报告的厂商", vendor)) }
            details += usbIDs(p, r)
            if let bcd = p.usbNumber("bcdDevice") {
                details.append(HWField("设备版本 · bcdDevice", usbHex(bcd)))
            } else if let v = r.usbString("USBDeviceKeyProductVersion", "bcd_device", "version") {
                details.append(HWField("设备版本（系统报告）", v))
            }
            if let bcd = p.usbNumber("bcdUSB") {
                details.append(HWField("USB 描述符版本", String(format: "%x.%02x", bcd >> 8, bcd & 0xff) + " · " + usbHex(bcd)))
            }
            if let code = p.usbNumber("bDeviceClass") {
                let values = ["bDeviceClass", "bDeviceSubClass", "bDeviceProtocol"].compactMap { p.usbNumber($0) }.map { usbHex($0,2) }
                details.append(HWField("类 / 子类 / 协议", usbType(code) + " · " + values.joined(separator: "/")))
            }
            if let current = p.usbString("kUSBCurrentConfiguration") {
                details.append(HWField("当前配置值", current))
            }
            if let count = p.usbString("bNumConfigurations") { details.append(HWField("配置数", count)) }
            if let serial = p.usbString("kUSBSerialNumberString", "USB Serial Number") ?? r.usbString("USBDeviceKeySerialNumber", "serial_num") {
                details.append(HWField("序列号", serial, sensitive: true))
            }
            if let id = p.usbString("kUSBContainerID") { details.append(HWField("容器 ID", id, sensitive: true)) }
            power += usbBudget(p, r)
            for (key,label) in [("kUSBWakePortCurrentLimit","上游端口唤醒限流"),("kUSBSleepPortCurrentLimit","上游端口睡眠限流")] {
                if let value = upstream.usbString(key) { power.append(HWField(label, value + " mA")) }
            }
        }
        let path = parentPath + [controller ? title : (port ?? location ?? title)]
        if let location { link.append(HWField("位置 ID", location)) }
        if !controller { link.append(HWField("连接路径", path.joined(separator: " → "))) }
        if let hardware = r.usbString("USBKeyHardwareType") {
            let translated = ["Built-in":"内建", "Removable":"可移除", "Non-removable":"不可移除"]
            link.append(HWField("硬件类型（系统报告）", translated[hardware] ?? hardware))
        }

        var children = [HWNode]()
        var connected = [Int: String]()
        if path.count <= 12 {
            usbEachChild(entry, "IOUSB") { child in
                let index = upstreamIndex(child, service.ports)
                let childPort = index.map { service.ports[$0] } ?? [:]
                let item = node(child, parentPath: path, upstream: childPort, socket: connector, tunneled: tunnel)
                if let index { connected[index] = item.title + (item.badge.isEmpty ? "" : " · " + item.badge) }
                children.append(item)
            }
        }
        if controller {
            func count(_ node: HWNode) -> Int { 1 + node.children.reduce(0) { $0 + count($1) } }
            let total = children.reduce(0) { $0 + count($1) }
            link.append(HWField("下游 USB 节点", "共 \(total) 个，直连 \(children.count) 个"))
            link.append(HWField("端口说明", "同一物理接口可对应多条 USB 支路。此处只统计 USB 枚举结果，雷电设备单列。"))
        }
        var groups = [HWGroup(controller ? "USB 主控制器" : "USB 连接", link + service.bindings)]
        if !service.modes.isEmpty { groups.append(HWGroup("替代模式 · Billboard", service.modes)) }
        if !service.hardware.isEmpty { groups.append(HWGroup("设备与驱动报告的芯片信息", service.hardware)) }
        if !details.isEmpty { groups.append(HWGroup("标识与设备描述符", details)) }
        if !service.ports.isEmpty {
            let ports = service.ports.enumerated().sorted { ($0.element.usbNumber("port") ?? 0) < ($1.element.usbNumber("port") ?? 0) }
            let rows = ports.map { index, port -> HWField in
                let id = usbLocation(port)
                let proto = ["4.0","3.x","2.0","1.x"].first { port["UsbProtocol (\($0))"] as? Bool == true }
                let label = [usbPort(port) ?? "端口", proto.map { "USB " + $0 }].compactMap { $0 }.joined(separator: " · ")
                let target = connected[index] ?? "未枚举设备"
                let value = [target, usbPortPath(port), id.map { usbHex($0, 8) }, port.usbString("kUSBWakePortCurrentLimit").map { "限流 \($0) mA" }].compactMap { $0 }.joined(separator: " · ")
                return HWField(label, value)
            }
            groups.append(HWGroup("逻辑端口 · \(ports.count)", rows))
        }
        if !power.isEmpty { groups.append(HWGroup("供电预算与限流（非实测功耗）", power)) }
        if !interfaces.isEmpty { groups.append(HWGroup("接口 · 类 / 子类 / 协议", interfaces.map(usbInterface))) }
        if !service.drivers.isEmpty { groups.append(HWGroup("绑定驱动 · 包标识与已安装版本", service.drivers)) }
        var raw = [HWField("注册类", usbName(entry, getClass: true))]
        if let id = usbEntryID(entry) { raw.append(HWField("注册表条目 ID", String(format: "0x%llx", id))) }
        if let v = p.usbString("UsbLinkSpeed") { raw.append(HWField("UsbLinkSpeed", v + " b/s")) }
        for key in ["USBSpeed", "USB Address", "USBPortType", "UsbExclusiveOwner", "bMaxPacketSize0", "iManufacturer", "iProduct", "iSerialNumber"] {
            if let v = p.usbString(key) { raw.append(HWField(key, v)) }
        }
        if let c = upstream.usbString("usbClass") { raw.append(HWField("上游端口类", c)) }
        if let v = upstream.usbString("port-status") { raw.append(HWField("上游 port-status", v)) }
        if let stats = upstream["port-statistics"] as? USBProps {
            if let n = stats.usbString("kPortStatConnectCount") { raw.append(HWField("上游端口连接计数", n)) }
            for key in stats.keys.sorted() where key.contains("Failure") || key.contains("Error") {
                if let n = stats.usbNumber(key), n > 0 { raw.append(HWField(key, String(n))) }
            }
        }
        groups.append(HWGroup("IORegistry", raw))
        let badge = controller ? (children.isEmpty ? "无 USB 设备" : "\(children.count) 个直连") : (speed ?? "")
        return HWNode(title, subtitle: short.joined(separator: " · "), icon: icon, badge: badge, groups: groups, children: children)
    }
}

private func usbReportFallback(_ r: USBProps, controller: Bool) -> HWNode {
    var fields = usbIDs([:], r)
    let speed = usbLink([:], r)
    if let speed { fields.append(HWField("USB 链路速率", speed)) }
    if let location = usbLocation(r) { fields.append(HWField("位置 ID", usbHex(location, 8))) }
    let metadata: [(String, [String])] = [
        ("设备报告的厂商", ["USBDeviceKeyVendorName","manufacturer"]),
        ("设备版本", ["USBDeviceKeyProductVersion","bcd_device","version"]),
        ("USB4 隧道", ["USBDeviceKeyUSB4Tunnel"]),
        ("硬件类型", ["USBKeyHardwareType","built_in"]),
        ("控制器驱动", ["Driver","host_controller","host_controller_driver"]),
        ("序列号", ["USBDeviceKeySerialNumber", "serial_num","serial_number"])
    ]
    for (name, keys) in metadata {
        if let value = keys.compactMap({ r.usbString($0) }).first {
            fields.append(HWField(name, value, sensitive: name == "序列号"))
        }
    }
    fields += usbControllerPCI(r)
    let items = (r["_items"] as? [USBProps] ?? []).map { usbReportFallback($0, controller: false) }
    var groups = [HWGroup("USB 系统报告", fields)]
    let budget = usbBudget([:],r)
    if !budget.isEmpty { groups.append(HWGroup("供电预算与限流（非实测功耗）", budget)) }
    let title = controller ? usbControllerTitle(r,[:]) : (r.usbString("_name") ?? "USB 设备")
    return HWNode(title, subtitle: "系统报告", icon: "cable.connector",
                  badge: speed ?? "", groups: groups, children: items)
}

func collectUSB() -> [HWNode] {
    var reports = profiler("SPUSBHostDataType", timeout: 10)
    if reports.isEmpty { reports = profiler("SPUSBDataType", timeout: 10) }
    var byLocation = [Int: [USBProps]]()
    func add(_ r: USBProps, controller: Bool) {
        if let address = usbLocation(r) {
            var info = r
            info["rootBus"] = controller
            byLocation[address, default: []].append(info)
        }
        (r["_items"] as? [USBProps] ?? []).forEach { add($0, controller: false) }
    }
    reports.forEach { add($0, controller: true) }
    let tree = USBTree(report: byLocation)
    var roots = [HWNode]()
    let entry = IORegistryGetRootEntry(mach_port_t(0))
    if entry != 0 {
        defer { IOObjectRelease(entry) }
        usbEachChild(entry, "IOUSB") { roots.append(tree.node($0)) }
    }
    if roots.isEmpty { return reports.map { usbReportFallback($0, controller: true) } }
    return roots.sorted {
        if $0.children.isEmpty != $1.children.isEmpty { return !$0.children.isEmpty }
        return $0.title < $1.title
    }
}
