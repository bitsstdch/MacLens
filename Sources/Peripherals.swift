// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation
import CoreGraphics
import CoreAudio

// Read only system inventory, never open HID, camera or audio streams.
private typealias PeriRecord = [String: Any]

private extension Dictionary where Key == String, Value == Any {
    func item(_ key: String) -> PeriRecord { self[key] as? PeriRecord ?? [:] }
    func rows(_ key: String) -> [PeriRecord] { self[key] as? [PeriRecord] ?? [] }
    func str(_ key: String) -> String {
        if let value = self[key] as? String { return value.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let number = self[key] as? NSNumber { return number.stringValue }
        return ""
    }
    func num(_ key: String) -> Int? { Int(str(key)) }
    func flag(_ key: String) -> Bool? { (self[key] as? NSNumber)?.boolValue }
    func state(_ key: String) -> String { flag(key).map { $0 ? "是" : "否" } ?? "" }
    func hex(_ key: String, _ width: Int = 4) -> String {
        guard let v = num(key), v >= 0 else { return "" }
        return String(format: "0x%0*llX", Int32(width), UInt64(v))
    }
    func spHex(_ key: String) -> Int? {
        if self[key] is NSNumber { return num(key) }
        return Int(str(key).lowercased().replacingOccurrences(of: "0x", with: ""), radix: 16)
    }
    var displayID: CGDirectDisplayID? {
        let id = str("_spdisplays_displayID").lowercased()
        let n = id.hasPrefix("0x") ? UInt32(id.dropFirst(2), radix: 16) : UInt32(id)
        guard let n, n != 0 else { return nil }
        return n
    }
}

private func joinedP(_ items: [String], _ separator: String = " · ") -> String {
    items.filter { !$0.isEmpty }.joined(separator: separator)
}

private func groupP(_ title: String, _ fields: [HWField]) -> HWGroup {
    HWGroup(title, fields.filter { !$0.value.isEmpty })
}

private func driversP(_ d: PeriRecord) -> [HWField] {
    [HWField("驱动类", d.str("IOObjectClass")), HWField("驱动包", d.str("CFBundleIdentifier")),
     HWField("用户态驱动", d.str("IOUserClass")), HWField("DriverKit 服务", d.str("IOUserServerName")),
     HWField("提供者", d.str("IOProviderClass")), HWField("注册表 ID", d.hex("IORegistryEntryID", 8))]
}

private func regP(_ selector: String, _ name: String) -> [PeriRecord] {
    registry(["-r", "-d", "1", selector, name])
}

private func translateP(_ name: String) -> String {
    let map = ["spdisplays_yes":"是", "spdisplays_no":"否", "spdisplays_off":"关闭", "spdisplays_on":"开启",
               "spdisplays_supported":"支持", "spdisplays_builtin":"内建", "spdisplays_connection_type_internal":"内建",
               "spdisplays_spdisplays_built-in":"内建", "spdisplays_connection_type_displayport":"DisplayPort",
               "spdisplays_connection_type_hdmi":"HDMI", "attrib_on":"已开启", "attrib_off":"已关闭",
               "coreaudio_device_type_builtin":"内建", "coreaudio_device_type_displayport":"DisplayPort",
               "coreaudio_device_type_bluetooth":"蓝牙", "coreaudio_device_type_hdmi":"HDMI",
               "coreaudio_device_type_usb":"USB", "coreaudio_device_type_virtual":"虚拟",
               "coreaudio_device_type_unknown":"未报告", "spaudio_default":"默认", "spaudio_yes":"是",
               "spaudio_no":"否", "Mouse":"鼠标", "Trackpad":"触控板", "Keyboard":"键盘",
               "Headphones":"耳机", "Headset":"耳麦", "Speaker":"扬声器", "Gamepad":"游戏手柄"]
    return map[name] ?? name
}

func collectPeripherals(_ displays: DisplaySnapshot = DisplaySnapshot()) -> [HWNode] {
    var report = PeriRecord()
    let types = ["SPDisplaysDataType", "SPAudioDataType", "SPCameraDataType", "SPBluetoothDataType"]
    if let data = runCommand("/usr/sbin/system_profiler", ["-json"] + types.dropFirst(), timeout: 25),
       let obj = try? JSONSerialization.jsonObject(with: data) as? PeriRecord { report = obj }
    let batteries = regP("-k", "BatteryPercent")
    var result = displayNodesP(displays.load())
    let controllers = report.rows(types[3])
    for controller in controllers.isEmpty ? [PeriRecord()] : controllers {
        result.append(bluetoothP(controller, batteries))
    }
    let audio = report.rows(types[1])
    let devices = audio.flatMap { record -> [PeriRecord] in
        if record.keys.contains(where: { $0.hasPrefix("coreaudio_device_") }) { return [record] }
        return record.rows("_items")
    }
    result.append(audioP(devices))
    result.append(cameraP(report[types[2]] as? [PeriRecord]))
    let hid = regP("-c", "IOHIDDevice")
    for sensors in [false, true] {
        let records = hid.filter { (["SPU", "SPMI"].contains($0.str("Transport"))) == sensors }
        if !records.isEmpty { result.append(hidGroupP(records, batteries, sensors)) }
    }
    return result
}

// MARK: Display modes and DisplayPort routing

private struct ScreenP {
    var sp = PeriRecord()
    var gpu = ""
    var panel = false
    var fb = PeriRecord()
    var port = PeriRecord()

    var product: PeriRecord { fb.item("DisplayAttributes").item("ProductAttributes") }
    var productID: Int? { sp.spHex("_spdisplays_display-product-id") ?? product.num("ProductID") ?? port.num("ProductID") }
    var serial: Int? { sp.spHex("_spdisplays_display-serial-number") ?? product.num("SerialNumber") ?? port.num("SerialNumber") }
    var name: String { [sp.str("_name"), product.str("ProductName"), port.str("ProductName")].first { !$0.isEmpty } ?? "" }

    func matches(_ entry: PeriRecord) -> Bool {
        if let a = productID, let b = entry.num("ProductID"), a > 0, b > 0, a != b { return false }
        let vendor = entry.num("LegacyManufacturerID")
        if let a = sp.spHex("_spdisplays_display-vendor-id"), let b = vendor, a != b { return false }
        if let a = serial, let b = entry.num("SerialNumber"), a > 0, b > 0 { return a == b }
        if !name.isEmpty && name == entry.str("ProductName") { return true }
        return vendor != nil && vendor == sp.spHex("_spdisplays_display-vendor-id") && productID != nil && productID == entry.num("ProductID")
    }
}

/// Resolve only one-to-one associations. Two identical panels may expose the same product ID.
private func uniqueMatchesP(_ choices: [[Int]]) -> [Int:Int] {
    let counts = Dictionary(grouping: choices.flatMap { $0 }, by: { $0 }).mapValues { $0.count }
    var result: [Int:Int] = [:]
    for (offset, ids) in choices.enumerated() {
        if ids.count == 1, let id = ids.first, counts[id] == 1 { result[offset] = id }
    }
    return result
}

private func cgInfoP(_ id: CGDirectDisplayID, report: PeriRecord) -> PeriRecord {
    var info = report
    guard id != 0, CGDisplayIsOnline(id) != 0 else { return info }
    info["_spdisplays_displayID"] = id
    for (key, n) in [("_spdisplays_display-vendor-id", CGDisplayVendorNumber(id)),
                     ("_spdisplays_display-product-id", CGDisplayModelNumber(id)),
                     ("_spdisplays_display-serial-number", CGDisplaySerialNumber(id))]
        where n > 0 && info.str(key).isEmpty {
        info[key] = String(n, radix:16)
    }
    if info.str("spdisplays_online").isEmpty { info["spdisplays_online"] = "是" }
    if info.str("spdisplays_main").isEmpty { info["spdisplays_main"] = CGDisplayIsMain(id) != 0 ? "是" : "否" }
    return info
}

private func displayNodesP(_ graphics: [PeriRecord]) -> [HWNode] {
    var screens: [ScreenP] = []
    for gpu in graphics {
        let monitors = gpu.rows("spdisplays_ndrvs")
        for raw in monitors.isEmpty ? gpu.rows("_items") : monitors {
            let id = raw.displayID
            let sp = id.map { cgInfoP($0, report:raw) } ?? raw
            let kind = [sp.str("spdisplays_connection_type"),sp.str("spdisplays_display_type")].joined(separator:" ").lowercased()
            let panel = id.map { CGDisplayIsBuiltin($0) != 0 } == true ||
                kind.contains("internal") || kind.contains("built-in") || kind.contains("builtin")
            let model = gpu.str("sppci_model")
            screens.append(ScreenP(sp: sp, gpu: model.isEmpty ? gpu.str("_name") : model, panel: panel))
        }
    }
    if screens.allSatisfy({ $0.sp.displayID != nil }) {
        var count: UInt32 = 0
        if CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0, count <= 256 {
            var ids = [CGDirectDisplayID](repeating:0, count:Int(count))
            let capacity = count
            if CGGetOnlineDisplayList(capacity, &ids, &count) == .success {
                for id in ids.prefix(Int(count)) where id != 0 && !screens.contains(where: { $0.sp.displayID == id }) {
                    let sp = cgInfoP(id, report:[:])
                    if !sp.isEmpty { screens.append(ScreenP(sp:sp, panel:CGDisplayIsBuiltin(id) != 0)) }
                }
            }
        }
    }
    let drivers = regP("-c", "IOMobileFramebufferShim")
    let fbs = (drivers.isEmpty ? regP("-k","DisplayAttributes") : drivers).filter {
        !$0.item("DisplayAttributes").item("ProductAttributes").isEmpty ||
            (($0.num("DisplayWidth") ?? 0) > 0 && ($0.num("DisplayHeight") ?? 0) > 0)
    }
    let links = regP("-c", "IOPortTransportStateDisplayPort")
    let hints = links.isEmpty ? [] : regP("-k", "DisplayHints").filter { !$0.item("DisplayHints").isEmpty }
    return assembleScreensP(screens, fbs, links, hints)
}

private func assembleScreensP(_ known: [ScreenP], _ fbs: [PeriRecord], _ links: [PeriRecord], _ hints: [PeriRecord]) -> [HWNode] {
    var screens = known
    let fbMatches = uniqueMatchesP(fbs.map { fb in
        let product = fb.item("DisplayAttributes").item("ProductAttributes")
        let builtin = fb.flag("Built-In") ?? fb.flag("BuiltIn")
        return known.indices.filter { i in
            let screen = known[i]
            if let builtin, builtin != screen.panel { return false }
            return screen.matches(product) || (product.isEmpty && builtin == true && screen.panel)
        }
    })
    for (index, fb) in fbs.enumerated() {
        if let i = fbMatches[index] { screens[i].fb = fb }
        else { screens.append(ScreenP(fb:fb)) }
    }
    let linkMatches = uniqueMatchesP(links.map { link in
        guard link.flag("Active") == true else { return [] }
        return screens.indices.filter { !screens[$0].panel && screens[$0].matches(link) }
    })
    for (index, i) in linkMatches { screens[i].port = links[index] }
    var attached = [HWNode](), separate = [HWNode]()
    for screen in screens {
        let identity = screen.fb.str("EDID UUID")
        let unique = !identity.isEmpty && fbs.filter { $0.str("EDID UUID") == identity }.count == 1
        let info = unique ? hints.filter { $0.item("DisplayHints").str("EDID UUID") == identity } : []
        var item = screenP(screen, info)
        if screen.sp.isEmpty {
            item.title = joinedP(["显示驱动",screen.name.isEmpty ? screen.fb.str("IONameMatched") : screen.name])
            separate.append(item)
        } else { attached.append(item) }
    }
    if attached.isEmpty {
        attached.append(HWNode("显示器",subtitle:"未获取到在线显示器",icon:"display",groups:[
            HWGroup("显示设备",[HWField("状态","系统报告和 Core Graphics 未列出可识别的显示器。")])]))
    }
    if !separate.isEmpty {
        attached.append(HWNode("未关联的显示驱动",subtitle:"保留独立记录",icon:"display",groups:[
            HWGroup("驱动匹配",[HWField("状态","无法唯一对应已列出的屏幕，这些记录不计作额外显示器。")])], children:separate))
    }
    for (i,link) in links.enumerated() where linkMatches[i] == nil {
        let title = joinedP([link.str("ParentBuiltInPortTypeDescription"), link.str("ParentBuiltInPortNumber")], " ")
        var item = screenP(ScreenP(port:link),[])
        item.title = title.isEmpty ? "视频接口" : title
        item.subtitle = joinedP([link.str("ProductName"),link.str("TransportDescription")])
        item.icon = "cable.connector"
        item.badge = link.flag("Active").map { $0 ? "已连接" : "未连接" } ?? "状态未报告"
        attached.append(item)
    }
    return attached
}

private func portFieldsP(_ p: PeriRecord) -> [HWField] {
    var fields = [HWField("系统路径", p.str("TransportDescription")),
                  HWField("传输协议", p.str("TransportTypeDescription")),
                  HWField("隧道传输", p.state("Tunneled")),
                  HWField("单通道速率", p.str("LinkRateDescription").replacingOccurrences(of: "No Link", with: "无链路")),
                  HWField("当前通道数", p.str("LaneCount")), HWField("最大通道数", p.str("MaxLaneCount"))]
    if let lanes = p.num("LaneCount"), lanes > 0,
       let rates = p["NominalSignalingFrequenciesHz"] as? [NSNumber], rates.count == 1,
       let rate = rates.first?.doubleValue, rate > 0 {
        let total = rate * Double(lanes) / 1e9
        fields.append(HWField("链路总线速率", String(format: "%.2f Gbit/s（含编码开销）", total)))
        let coding = p.str("LinkRateDescription").uppercased()
        if !coding.contains("UHBR") && (coding.contains("HBR") || coding.contains("RBR")) {
            fields.append(HWField("8b/10b 编码后", String(format: "%.2f Gbit/s（理论值）", total * 0.8)))
        }
    }
    fields += [HWField("接收端 ID", p.str("SinkDeviceID")), HWField("接收端 OUI", (p["SinkDeviceOUI"] as? Data)?.map { String(format: "%02X", $0) }.joined(separator: ":") ?? ""),
               HWField("设备数", p.str("SinkCount")), HWField("热插拔信号", p.str("HPD_StateDescription")),
               HWField("驱动状态", p.str("DriverStatusDescription") == "Ready" ? "就绪" : p.str("DriverStatusDescription")), HWField("服务类", p.str("IOObjectClass"))]
    return fields
}

private func timingFieldsP(_ timings: [PeriRecord]) -> [HWField] {
    var rates: [String: Set<Double>] = [:]
    for mode in timings where mode.flag("IsVirtual") == false {
        let h = mode.item("HorizontalAttributes"), v = mode.item("VerticalAttributes")
        guard let width = h.num("Active"), let height = v.num("Active"),
              let raw = v.num("SyncRate"), raw > 0 else { continue }
        let description = "\(width) × \(height)" + (mode.flag("IsInterlaced") == true ? "i" : "")
        rates[description,default:[]].insert(Double(raw)/65536)
    }
    return rates.keys.sorted { $0.localizedStandardCompare($1) == .orderedDescending }.map { label in
        let values = (rates[label] ?? []).sorted().map { String(format:"%.5g", $0) }.joined(separator:"、")
        return HWField(label,values + " Hz")
    }
}

private func screenP(_ screen: ScreenP, _ hints: [PeriRecord]) -> HWNode {
    let sp = screen.sp, fb = screen.fb, link = screen.port
    let d = screen.product, a = fb.item("DisplayAttributes"), hint = hints.first?.item("DisplayHints") ?? [:]
    let name = !screen.name.isEmpty ? screen.name : screen.panel ? "内建显示器" : joinedP(["显示器",sp.str("_spdisplays_displayID")]," ")
    var groups: [HWGroup] = []
    var mode = [HWField("图形芯片", screen.gpu), HWField("主显示器", translateP(sp.str("spdisplays_main"))),
                HWField("在线", translateP(sp.str("spdisplays_online"))), HWField("镜像", translateP(sp.str("spdisplays_mirror"))),
                HWField("自动亮度", translateP(sp.str("spdisplays_ambient_brightness"))),
                HWField("显示模式", sp.str("spdisplays_resolution")), HWField("像素", sp.str("_spdisplays_pixels")),
                HWField("接口", translateP(sp.str("spdisplays_connection_type"))),
                HWField("帧缓冲色深", sp.str("spdisplays_depth")), HWField("HDR", translateP(sp.str("spdisplays_hdr")))]
    let timingID = fb.num("DPTimingModeId")
    let timings = fb.rows("TimingElements")
    let timing = timings.first { timingID != nil && $0.num("ID") == timingID } ?? [:]
    let v = timing.item("VerticalAttributes"), h = timing.item("HorizontalAttributes")
    var pixels = sp.str("_spdisplays_pixels").replacingOccurrences(of: " x ", with: " × ")
    if let w = fb.num("DisplayWidth"), let height = fb.num("DisplayHeight"), w > 0, height > 0 {
        pixels = "\(w) × \(height)"
        mode.append(HWField("驱动像素尺寸", pixels))
    }
    var hz = v.num("SyncRate").map { Double($0) / 65536.0 } ?? 0
    if let id = sp.displayID, CGDisplayIsOnline(id) != 0 {
        mode.append(HWField("显示器 ID",String(id)))
        if let value = CGDisplayCopyDisplayMode(id) {
            if value.refreshRate > 0 { hz = value.refreshRate }
            if pixels.isEmpty, value.pixelWidth > 0, value.pixelHeight > 0 { pixels = "\(value.pixelWidth) × \(value.pixelHeight)" }
            mode.append(HWField("逻辑分辨率", "\(value.width) × \(value.height)"))
            mode.append(HWField("渲染像素", "\(value.pixelWidth) × \(value.pixelHeight)"))
        }
        if let space = CGDisplayCopyColorSpace(id).name {
            let name = (space as String).replacingOccurrences(of: "kCGColorSpace", with: "").replacingOccurrences(of:"DisplayP3",with:"Display P3")
            mode.append(HWField("系统色彩空间", name))
        }
        mode.append(HWField("旋转", String(format: "%.0f°", CGDisplayRotation(id))))
    }
    let rate = hz > 0 ? String(format: "%.2f Hz", hz).replacingOccurrences(of: ".00 ", with: " ") : ""
    if !rate.isEmpty { mode.append(HWField("模式刷新率", rate)) }
    if let y = v.num("PreciseSyncRate"), y > 0 {
        let exact = Double(y) / 65536
        mode += [HWField("垂直时序", String(format: "%.3f Hz", exact)), HWField("时序 ID", timing.str("ID"))]
        if let ht = h.num("Total"), let vt = v.num("Total"), ht > 0, vt > 0 {
            mode.append(HWField("含消隐总尺寸", "\(ht) × \(vt)"))
            mode.append(HWField("时序折算像素时钟", String(format: "%.3f MHz", Double(ht) * Double(vt) * exact / 1e6)))
        }
    }
    groups.append(groupP("显示模式", mode))
    if !link.isEmpty { groups.append(groupP("视频链路", portFieldsP(link))) }
    var caps = [HWField("可变刷新率", a.state("SupportsVariableRefreshRate")), HWField("PQ", a.state("SupportsPQEOTF")),
                HWField("HLG", a.state("SupportsHLGEOTF")), HWField("HDR 静态元数据", a.state("SupportsHDRStaticMetadataType1")),
                HWField("BT.2020 RGB", a.state("SupportsBT2020RGB")), HWField("BT.2020 YCC", a.state("SupportsBT2020YCC"))]
    if let depth = hint.num("MaxBpc"), depth > 0 { caps.append(HWField("链路声明最大色深", "\(depth) bpc")) }
    if let lo = a.num("MinimumRefreshRate"), let hi = a.num("MaximumRefreshRate"), lo > 0, hi >= lo { caps.insert(HWField("刷新率范围", "\(lo)–\(hi) Hz"), at: 0) }
    if let width = a.num("MaxHorizontalImageSize"), let height = a.num("MaxVerticalImageSize"), width > 0, height > 0 {
        caps.append(HWField("图像区域", "\(width) × \(height) cm"))
    }
    for (key, title) in [("Red","红原色"),("Green","绿原色"),("Blue","蓝原色"),("White","白点")] {
        let point = key == "White" ? a.item("DefaultWhitePoint") : a.item("Chromaticity").item(key)
        if let x = point.num("X"), let y = point.num("Y") {
            caps.append(HWField(title + " (x, y)", String(format: "%.4f, %.4f", Double(x)/65536, Double(y)/65536)))
        }
    }
    if let gamma = a.item("DefaultWhitePoint").num("Gamma") { caps.append(HWField("默认伽马",String(format:"%.2f",Double(gamma)/65536))) }
    groups.append(groupP("显示器声明能力", caps))
    groups.append(groupP("驱动列出的非虚拟时序", timingFieldsP(timings)))
    var identity = [HWField("制造商", d.str("ManufacturerID").isEmpty ? link.str("ManufacturerName") : d.str("ManufacturerID")),
                    HWField("厂商 ID", d.hex("LegacyManufacturerID").isEmpty ? sp.str("_spdisplays_display-vendor-id") : d.hex("LegacyManufacturerID")),
                    HWField("产品 ID", screen.productID.map {String(format:"0x%04llX", Int64($0))} ?? ""),
                    HWField("制造年份", d.str("YearOfManufacture").isEmpty ? sp.str("_spdisplays_display-year") : d.str("YearOfManufacture")),
                    HWField("制造周", d.str("WeekOfManufacture").isEmpty ? sp.str("_spdisplays_display-week") : d.str("WeekOfManufacture")),
                    HWField("序列号", screen.serial.map {String($0)} ?? "", sensitive:true),
                    HWField("EDID UUID", fb.str("EDID UUID"), sensitive:true)]
    var manufacturer = d.num("LegacyManufacturerID") ?? sp.spHex("_spdisplays_display-vendor-id")
    if let edid = link["EDID"] as? Data, edid.count >= 128 {
        let bytes = Array(edid)
        if bytes.starts(with: [0,255,255,255,255,255,255,0]), bytes.prefix(128).reduce(UInt8.zero, &+) == 0 {
            let code = Int(bytes[8]) << 8 | Int(bytes[9])
            if manufacturer != code { identity.append(HWField("EDID 厂商 ID", String(format:"0x%04X", code))) }
            manufacturer = code
        }
        let valid = bytes.count == 128 * (Int(bytes[126]) + 1) &&
            stride(from: 0, to: bytes.count, by: 128).allSatisfy { bytes[$0..<$0+128].reduce(UInt8.zero, &+) == 0 }
        identity += [HWField("EDID 版本","\(bytes[18]).\(bytes[19])"), HWField("EDID 长度","\(bytes.count) 字节"),
                     HWField("块校验和", valid ? "全部通过" : "不完整或异常"),
                     HWField("EDID 原始数据", bytes.map {String(format:"%02X", $0)}.joined(separator:" "), sensitive:true)]
    }
    identity += HardwareVendors.fields(.edid, id: manufacturer, label: "PnP 代码持有者")
    groups.append(groupP("设备标识", identity))
    var driver = driversP(fb)
    driver += [HWField("驱动匹配项", fb.str("IONameMatched")), HWField("DCP 索引", fb.str("DCPIndex")),
               HWField("上游 / 下游", joinedP([fb.item("Transport").str("Upstream"), fb.item("Transport").str("Downstream")], " → "))]
    for hint in hints { driver.append(HWField("显示路由", hint.str("IORegistryEntryName"))) }
    groups.append(groupP("显示驱动", driver))

    let lanes = link.num("LaneCount").map { " × \($0)" } ?? ""
    let summary = joinedP([pixels, link.str("LinkRateDescription") + lanes])
    return HWNode(name, subtitle: summary, icon: screen.panel ? "laptopcomputer" : "display",
                  badge: rate.isEmpty ? (screen.panel ? "内建" : "") : rate, groups:groups.filter { !$0.fields.isEmpty })
}

// MARK: Bluetooth

private func bluetoothP(_ report: PeriRecord, _ batteries: [PeriRecord]) -> HWNode {
    let ctrl = report.item("controller_properties")
    let connected = report.rows("device_connected")
    let idle = report["device_not_connected"] as? [PeriRecord]
    var fields = [HWField("状态", translateP(ctrl.str("controller_state"))), HWField("芯片", ctrl.str("controller_chipset")),
                  HWField("主机总线", ctrl.str("controller_transport")), HWField("固件", ctrl.str("controller_firmwareVersion")),
                  HWField("厂商 ID", ctrl.str("controller_vendorID")), HWField("产品 ID", ctrl.str("controller_productID")),
                  HWField("可被发现", translateP(ctrl.str("controller_discoverable"))),
                  HWField("服务", ctrl.str("controller_supportedServices")), HWField("地址", ctrl.str("controller_address"), sensitive:true)]
    fields += HardwareVendors.bluetoothFields(vendorID: ctrl["controller_vendorID"], source: ctrl["controller_vendorIDSource"],
                                               companyID: ctrl["controller_companyID"])
    if ctrl.isEmpty { fields.append(HWField("状态","系统报告未提供蓝牙控制器详情")) }
    var children: [HWNode] = []
    for data in connected {
        for name in data.keys.sorted() {
            let device = data.item(name)
            guard !device.isEmpty else { continue }
            let type = translateP(device.str("device_minorType"))
            let label = !type.isEmpty ? type : "蓝牙设备"
            let address = device.str("device_address").filter { $0.isHexDigit }.uppercased()
            let candidates = batteries.filter { item in
                if let mac = item["BD_ADDR"] as? Data, !address.isEmpty { return mac.map { String(format:"%02X", $0) }.joined() == address }
                return !name.isEmpty && item.str("Product") == name && item.str("Transport") == "Bluetooth" &&
                    connected.filter { $0[name] != nil }.count == 1
            }
            let battery = candidates.count == 1 ? candidates[0] : [:]
            var detail = [HWField("设备名",name, sensitive:true), HWField("类型",type), HWField("厂商", battery.str("Manufacturer")),
                          HWField("地址",device.str("device_address"), sensitive:true), HWField("厂商 ID",device.str("device_vendorID")),
                          HWField("产品 ID",device.str("device_productID")), HWField("固件",device.str("device_firmwareVersion")),
                          HWField("服务",device.str("device_services")), HWField("序列号",device.str("device_serialNumber"), sensitive:true),
                          HWField("左耳序列号",device.str("device_serialNumberLeft"), sensitive:true),
                          HWField("右耳序列号",device.str("device_serialNumberRight"), sensitive:true),
                          HWField("充电盒固件",device.str("device_caseVersion"))]
            detail += HardwareVendors.bluetoothFields(vendorID: device["device_vendorID"], source: device["device_vendorIDSource"],
                                                       companyID: device["device_companyID"])
            if let rssi = device.num("device_rssi") { detail.append(HWField("接收信号强度","\(rssi) dBm")) }
            var power = [HWField]()
            for (key,title) in [("device_batteryLevelMain","电量"),("device_batteryLevelLeft","左耳电量"),
                                ("device_batteryLevelRight","右耳电量"),("device_batteryLevelCase","充电盒电量")] {
                let value = device.str(key)
                let numeric = value.replacingOccurrences(of:"%",with:"").trimmingCharacters(in:.whitespaces)
                if let n = Double(numeric), (0...100).contains(n) { power.append(HWField(title,numeric + "%")) }
            }
            if let level = battery.num("BatteryPercent"), (0...100).contains(level) { power.append(HWField("HID 电量","\(level)%")) }
            let groups = [groupP("已连接设备",detail),groupP("电池",power),groupP("驱动",driversP(battery))]
            let icon = ["鼠标":"computermouse","耳机":"headphones","耳麦":"headphones","键盘":"keyboard","游戏手柄":"gamecontroller"][label] ?? "antenna.radiowaves.left.and.right"
            children.append(HWNode(label, subtitle:joinedP([device.str("device_vendorID"),device.str("device_productID")]," / "),
                                   icon:icon, badge:power.first?.value ?? "已连接", groups:groups.filter { !$0.fields.isEmpty }))
        }
    }
    let badge = children.isEmpty ? "" : "\(children.count) 台"
    fields.append(HWField("已连接",badge.isEmpty ? "系统报告未列出已连接设备" : badge))
    if let idle, !idle.isEmpty { fields.append(HWField("另有未连接记录","\(idle.count) 条")) }
    if !children.isEmpty { fields.append(HWField("连接速率","系统报告未公开蓝牙设备当前协商速率。")) }
    return HWNode(joinedP(["蓝牙",ctrl.str("controller_chipset")]), subtitle:joinedP([ctrl.str("controller_transport"),translateP(ctrl.str("controller_state"))]),
                  icon:"antenna.radiowaves.left.and.right", badge:badge,
                  groups:[groupP("蓝牙控制器",fields)], children:children)
}

// MARK: Audio


// Only property getters are used. Reading HAL's stream formats does not start an I/O session.
private struct AudioPortP {
    var id: AudioObjectID
    var name: String
    var plugin: String
    var inputs: [AudioObjectID]
    var outputs: [AudioObjectID]

    private static func values<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                  _ zero: T, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [T] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
              size > 0, size <= 1_048_576, Int(size) % MemoryLayout<T>.stride == 0 else { return [] }
        var buffer = [T](repeating: zero, count: Int(size) / MemoryLayout<T>.stride)
        let status = buffer.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr else { return [] }
        return Array(buffer.prefix(Int(size) / MemoryLayout<T>.stride))
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var value: Unmanaged<CFString>?
        var bytes = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &bytes, &value) == noErr, let cf = value else { return "" }
        return cf.takeRetainedValue() as String
    }

    static func inventory() -> [AudioPortP] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var plugins: [AudioObjectID: String] = [:]
        for pluginID in values(system,kAudioHardwarePropertyPlugInList,UInt32(0)) {
            let bundle = string(pluginID,kAudioPlugInPropertyBundleID)
            for id in values(pluginID,kAudioPlugInPropertyDeviceList,UInt32(0)) { plugins[id] = bundle }
        }
        return values(system, kAudioHardwarePropertyDevices, UInt32(0)).map { id in
            AudioPortP(id: id, name: string(id, kAudioObjectPropertyName), plugin:plugins[id] ?? "",
                       inputs: values(id, kAudioDevicePropertyStreams, UInt32(0), kAudioObjectPropertyScopeInput),
                       outputs: values(id, kAudioDevicePropertyStreams, UInt32(0), kAudioObjectPropertyScopeOutput))
        }
    }

    func info() -> HWGroup {
        var fields = [HWField("型号标识",Self.string(id, kAudioDevicePropertyModelUID),sensitive:true)]
        fields.append(HWField("音频插件", plugin))
        let supported = Self.values(id, kAudioDevicePropertyAvailableNominalSampleRates, AudioValueRange()).compactMap { r -> String? in
            guard r.mMinimum > 0, r.mMaximum >= r.mMinimum, r.mMaximum.isFinite else { return nil }
            return r.mMinimum == r.mMaximum ? String(format:"%.0f", r.mMinimum) : String(format:"%.0f–%.0f",r.mMinimum,r.mMaximum)
        }
        if !supported.isEmpty { fields.append(HWField("可用采样率",supported.joined(separator:"、") + " Hz")) }
        if let frames = Self.values(id, kAudioDevicePropertyBufferFrameSize, UInt32(0)).first {
            fields.append(HWField("I/O 缓冲区","\(frames) 帧"))
        }
        for (direction, streams, scope) in [("输入",inputs,kAudioObjectPropertyScopeInput),("输出",outputs,kAudioObjectPropertyScopeOutput)] where !streams.isEmpty {
            if let latency = Self.values(id,kAudioDevicePropertyLatency,UInt32(0),scope).first {
                fields.append(HWField(direction + "设备延迟","\(latency) 帧（不含额外流延迟）"))
            }
            for (idx, stream) in streams.enumerated() {
                if let f = Self.values(stream,kAudioStreamPropertyPhysicalFormat,AudioStreamBasicDescription()).first {
                    let code = f.mFormatID == 0 ? "" : String(bytes: [24,16,8,0].map { UInt8(truncatingIfNeeded: f.mFormatID >> $0) }, encoding:.ascii) ?? ""
                    let depth = f.mBitsPerChannel > 0 ? "\(f.mBitsPerChannel) bit" : ""
                    let rate = f.mSampleRate > 0 && f.mSampleRate.isFinite ? String(format:"%.0f Hz", f.mSampleRate) : ""
                    let channels = f.mChannelsPerFrame > 0 ? "\(f.mChannelsPerFrame) 声道" : ""
                    let detail = joinedP([code == "lpcm" ? "LPCM" : code, channels, depth, rate])
                    fields.append(HWField("\(direction)流 \(idx+1) 格式", detail))
                }
            }
        }
        return HWGroup("Core Audio 硬件抽象层", fields.filter { !$0.value.isEmpty })
    }
}

private func audioP(_ devices: [PeriRecord]) -> HWNode {
    let ports = AudioPortP.inventory()
    let endpoints = regP("-c", "IOAudio2Device")
    let codecs = regP("-k", "CodecRegisterDisplayBase").filter { $0.str("IONameMatched").hasPrefix("audio-") }
    var children = [HWNode]()
    for d in devices {
        let raw = d.str("_name")
        let transport = translateP(d.str("coreaudio_device_transport"))
        let input = (d.num("coreaudio_device_input") ?? 0) > 0, output = (d.num("coreaudio_device_output") ?? 0) > 0
        let direction = input && output ? "输入与输出" : input ? "输入" : output ? "输出" : "端点"
        let personal = !["内建","DisplayPort","HDMI","USB"].contains(transport)
        let name = personal || raw.isEmpty ? joinedP([transport == "未报告" ? "" : transport,"音频" + direction],"") : raw
        let rate = d.num("coreaudio_device_srate").flatMap { $0 > 0 ? "\($0) Hz" : nil } ?? ""
        let fields = [HWField("设备名",raw,sensitive:personal), HWField("制造商",d.str("coreaudio_device_manufacturer")),
                      HWField("传输",transport), HWField("采样率",rate), HWField("输入声道",d.str("coreaudio_device_input")),
                      HWField("输出声道",d.str("coreaudio_device_output")), HWField("输入源",translateP(d.str("coreaudio_input_source"))),
                      HWField("输出源",translateP(d.str("coreaudio_output_source"))),
                      HWField("默认输入",translateP(d.str("coreaudio_default_audio_input_device"))),
                      HWField("默认输出",translateP(d.str("coreaudio_default_audio_output_device"))),
                      HWField("系统提示音",translateP(d.str("coreaudio_default_audio_system_device")))]
        let driver = endpoints.filter { !raw.isEmpty && $0.str("device name") == raw }
        var groups = [groupP("Core Audio",fields)]
        if driver.count == 1, let dev = driver.first { groups.append(groupP("音频驱动", driversP(dev))) }
        let matches = ports.filter { port in
            !raw.isEmpty && port.name == raw && (!input || !port.inputs.isEmpty) && (!output || !port.outputs.isEmpty)
        }
        if matches.count == 1, let port = matches.first { groups.append(port.info()) }
        let isDefault = [d.str("coreaudio_default_audio_input_device"),d.str("coreaudio_default_audio_output_device")].contains("spaudio_yes")
        children.append(HWNode(name, subtitle:joinedP([isDefault ? "默认" + direction : direction, transport]), icon:input ? "mic" : "speaker.wave.2", badge:rate, groups:groups.filter { !$0.fields.isEmpty }))
    }
    if devices.isEmpty {
        for (index,port) in ports.enumerated() {
            let fields = [HWField("名称",port.name,sensitive:true),HWField("音频对象 ID",String(port.id))]
            children.append(HWNode("音频端点 \(index+1)", subtitle:port.plugin,icon:"waveform",
                groups:[groupP("Core Audio",fields),port.info()].filter { !$0.fields.isEmpty }))
        }
    }
    let badge = children.isEmpty ? "未列出" : "\(children.count) 个端点"
    var groups = [HWGroup("音频概览",[HWField("Core Audio 端点",badge),HWField("音频驱动端点",endpoints.isEmpty ? "未报告" : String(endpoints.count)),
                                   HWField("计量说明","采样率为每秒采样次数。流格式来自本机音频驱动，蓝牙空中编码及链路速率可能不同。")])]
    for c in codecs {
        let chip = c.str("IONameMatched").split(separator:",").last.map { String($0).uppercased() } ?? ""
        let extra = [HWField("匹配项",c.str("IONameMatched")), HWField("插孔状态",c.str("DCIDMode") == "Unplugged" ? "未插入" : c.str("DCIDMode")), HWField("检测到耳机",c.state("HPDetect")), HWField("检测到麦克风",c.state("MicDetect"))]
        groups.append(groupP(joinedP(["音频控制器",chip]), extra + driversP(c)))
    }
    let internalDevices = endpoints.filter { $0.flag("is private") == true }
    if !internalDevices.isEmpty {
        let names = internalDevices.map { HWField($0.str("IORegistryEntryName"),joinedP([$0.str("device name"),$0.str("IOObjectClass")])) }
        groups.append(groupP("内部音频端点",names))
    }
    return HWNode("音频", subtitle:"输入、输出与编解码器", icon:"speaker.wave.2", badge:badge, groups:groups, children:children)
}

// MARK: Camera

private func cameraP(_ cameras: [PeriRecord]?) -> HWNode {
    let entries = (cameras ?? []).filter { !$0.isEmpty }
    let badge = entries.isEmpty ? (cameras == nil ? "未报告" : "未列出") : "\(entries.count) 台"
    var groups = [HWGroup("设备枚举",[HWField("系统列出的摄像头",badge),HWField("采集方式","只读取系统报告与 ISP 属性，未开启摄像头或采集图像。")])]
    for dev in regP("-k", "ISPFirmwareVersion") {
        let info = [HWField("ISP 固件",dev.str("ISPFirmwareVersion")), HWField("构建时间",dev.str("ISPFirmwareLinkDate")),
                    HWField("已加载",dev.state("FirmwareLoaded")), HWField("前置相机活跃",dev.state("FrontCameraActive")),
                    HWField("前置相机传输中",dev.state("FrontCameraStreaming")),
                    HWField("模组序列号",dev.str("FrontCameraModuleSerialNumString"),sensitive:true)]
        groups.append(groupP("图像信号处理器", info + driversP(dev)))
    }
    let nodes = entries.enumerated().map { index, c -> HWNode in
        let model = c.str("spcamera_model-id"), raw = c.str("_name")
        let fields = [HWField("名称",raw,sensitive:true), HWField("型号",model, sensitive: model == raw), HWField("唯一标识",c.str("spcamera_unique-id"),sensitive:true)]
        return HWNode("摄像头 \(index+1)", subtitle:model == raw ? "" : model, icon:"camera", groups:[groupP("摄像头",fields)])
    }
    return HWNode("摄像头", subtitle:"相机与图像信号处理器", icon:"camera", badge:badge, groups:groups, children:nodes)
}

// MARK: HID device interfaces

private func hidGroupP(_ records: [PeriRecord], _ batteries: [PeriRecord], _ sensors: Bool) -> HWNode {
    let collections = Dictionary(grouping: records) { row in
        ["Product","LocationID","Transport","VendorID","ProductID"].map { row.str($0) }.joined(separator:"|")
    }
    var devices = [HWNode]()
    for key in collections.keys.sorted() {
        let interfaces = (collections[key] ?? []).sorted { ($0.num("IORegistryEntryID") ?? 0) < ($1.num("IORegistryEntryID") ?? 0) }
        guard let device = interfaces.first else { continue }
        let transport = device.str("Transport")
        let product = device.str("Product")
        let privateName = transport.lowercased().hasPrefix("bluetooth")
        let mouse = interfaces.contains { $0.num("PrimaryUsagePage") == 1 && $0.num("PrimaryUsage") == 2 }
        let keyboard = interfaces.contains { $0.num("PrimaryUsagePage") == 1 && $0.num("PrimaryUsage") == 6 }
        let generic = keyboard ? "键盘" : mouse ? "指向设备" : "HID 设备"
        let title = privateName || product.isEmpty ? joinedP([transport, generic]) : product
        let interval = Set(interfaces.compactMap { $0.num("ReportInterval") }.filter { $0 > 0 }).sorted()
        let declared = interval.map { String(format:"%.4g Hz", 1e6 / Double($0)) }.joined(separator:" / ")
        var details = [HWField("名称", product, sensitive:privateName), HWField("传输",transport),
                       HWField("制造商",device.str("Manufacturer")), HWField("VID",device.hex("VendorID")), HWField("PID",device.hex("ProductID")),
                       HWField("位置 ID",device.hex("LocationID",8), sensitive:privateName),
                       HWField("版本号",device.hex("VersionNumber")), HWField("序列号",device.str("SerialNumber"),sensitive:true),
                       HWField("声明报告频率",declared)]
        if transport.uppercased() == "USB" {
            details += HardwareVendors.fields(.usb, id: device["VendorID"], label: "USB VID 持有者")
        } else if privateName {
            details += HardwareVendors.bluetoothFields(vendorID: device["VendorID"], source: device["VendorIDSource"])
        }
        if let battery = batteries.first(where: { $0.str("Product") == product && $0.num("LocationID") == device.num("LocationID") }),
           let pct = battery.num("BatteryPercent"), (0...100).contains(pct) { details.append(HWField("电量", "\(pct)%")) }
        var groups = [groupP("HID 设备",details)]
        for (index,entry) in interfaces.enumerated() {
            let usage = joinedP([entry.hex("PrimaryUsagePage"),entry.hex("PrimaryUsage")]," / ")
            var fields = [HWField("用途页 / 用途",usage)]
            if let us = entry.num("ReportInterval"), us > 0 { fields.append(HWField("报告间隔", "\(us) µs")) }
            for (key,label) in [("MaxInputReportSize","最大输入报告"),("MaxOutputReportSize","最大输出报告"),("MaxFeatureReportSize","最大功能报告")] {
                if let size = entry.num(key) { fields.append(HWField(label, "\(size) 字节")) }
            }
            groups.append(groupP("HID 接口 \(index+1)",fields + driversP(entry)))
        }
        let icon = sensors ? "sensor" : keyboard ? "keyboard" : mouse ? "computermouse" : "gamecontroller"
        devices.append(HWNode(title, subtitle:joinedP([transport,"\(interfaces.count) 个接口"]),icon:icon,badge:declared,groups:groups))
    }
    let summary = [HWField("HID 接口","\(records.count)"),HWField("分组依据","产品名、位置 ID、传输方式及 VID/PID 相同的接口归入同组。"),
                   HWField("报告频率","按驱动声明的报告间隔换算，未监听输入事件。")]
    return HWNode(sensors ? "机内传感器" : "键鼠与 HID", subtitle:sensors ? "SPU 与 SPMI 接口" : "人机接口设备",
                  icon:sensors ? "sensor" : "keyboard", badge:"\(devices.count) 组",groups:[HWGroup("HID 概览",summary)],children:devices)
}
