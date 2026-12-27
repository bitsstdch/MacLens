// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation
import IOKit

// Reads IOService properties and parent/child relations only. Never opens an
// IOUserClient or a raw disk. Each owned IOKit handle is released exactly once.
private typealias DiskMap = [String: Any]

private final class StorageEntry {
    let port: io_registry_entry_t
    init(_ owned: io_registry_entry_t) { port = owned }
    deinit { IOObjectRelease(port) }

    lazy var properties: DiskMap = {
        var result: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(port, &result, nil, 0) == KERN_SUCCESS else { return [:] }
        return result?.takeRetainedValue() as? DiskMap ?? [:]
    }()
    lazy var kind: String = (IOObjectCopyClass(port)?.takeRetainedValue() as String?) ?? ""
    lazy var id: UInt64 = {
        var result: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(port, &result)
        return result
    }()
    lazy var baseName: String = {
        var name = [CChar](repeating: 0, count: 256)
        IORegistryEntryGetName(port, &name)
        return String(cString: name)
    }()
    lazy var name: String = {
        var location = [CChar](repeating: 0, count: 256)
        IORegistryEntryGetLocationInPlane(port, kIOServicePlane, &location)
        let suffix = String(cString: location)
        return baseName + (suffix.isEmpty ? "" : "@" + suffix)
    }()
    var parent: StorageEntry? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(port, kIOServicePlane, &parent) == KERN_SUCCESS, parent != 0 else { return nil }
        return StorageEntry(parent)
    }
    var children: [StorageEntry] {
        var items: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(port, kIOServicePlane, &items) == KERN_SUCCESS else { return [] }
        return Self.read(items)
    }
    func isService(_ type: String) -> Bool {
        kind == type || IOObjectConformsTo(port, type) != 0
    }
    static func matching(_ type: String) -> [StorageEntry] {
        var items: io_iterator_t = 0
        guard IOServiceGetMatchingServices(mach_port_t(0), IOServiceMatching(type), &items) == KERN_SUCCESS else { return [] }
        return read(items)
    }
    private static func read(_ items: io_iterator_t) -> [StorageEntry] {
        defer { IOObjectRelease(items) }
        var entries: [StorageEntry] = []
        while true {
            let item = IOIteratorNext(items)
            if item == 0 { return entries }
            entries.append(StorageEntry(item))
        }
    }
}

private enum StorageScan {
    typealias Entry = StorageEntry

    static func text(_ value: Any?) -> String {
        if let data = value as? Data {
            if !data.isEmpty && data.allSatisfy({ $0 == 0 || (32...126).contains($0) }) {
                return data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.joined(separator: " · ")
            }
            return data.prefix(32).map { String(format: "%02X", $0) }.joined(separator: " ")
        }
        if let a = value as? [Any] { return a.map { text($0) }.joined(separator: " · ") }
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "是" : "否" }
            return n.stringValue
        }
        return (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
    }

    static func number(_ value: Any?) -> UInt64? {
        if let n = value as? NSNumber { return n.uint64Value }
        if let data = value as? Data, !data.isEmpty, data.count <= 8 {
            return data.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        }
        let s = text(value)
        if s.lowercased().hasPrefix("0x") { return UInt64(s.dropFirst(2), radix: 16) }
        return UInt64(s)
    }

    static func hex(_ value: Any?, _ digits: Int = 4) -> String {
        guard let n = number(value) else { return "" }
        return String(format: "0x%0*llX", Int32(digits), n)
    }

    static func bytes(_ value: Any?, short: Bool = false) -> String {
        guard let n = number(value) else { return "" }
        let unit = ["B", "KB", "MB", "GB", "TB", "PB", "EB"]
        var x = Double(n), i = 0
        while x >= 1000 && i < unit.count - 1 { x /= 1000; i += 1 }
        if i == 0 { return "\(n) B" }
        return String(format: "%.2f ", x) + unit[i] + (short ? "" : "  (\(n) B)")
    }

    static func fields(_ map: DiskMap, _ keys: [(String, String)]) -> [HWField] {
        keys.compactMap { key, name in
            let s = text(map[key])
            return s.isEmpty ? nil : HWField(name, s)
        }
    }
    static func firstText(_ values: Any?...) -> String {
        for value in values {
            let s = text(value)
            if !s.isEmpty { return s }
        }
        return ""
    }
    static func valid(_ groups: [HWGroup]) -> [HWGroup] {
        groups.compactMap { group in
            let values = group.fields.filter { !$0.value.isEmpty }
            return values.isEmpty ? nil : HWGroup(group.title, values)
        }
    }

    static func driver(_ entries: [Entry]) -> HWGroup {
        var seen: Set<String> = []
        let list = entries.compactMap { item -> HWField? in
            let bundle = text(item.properties["CFBundleIdentifier"] ?? item.properties["IOPersonalityPublisher"])
            guard !bundle.isEmpty, seen.insert(item.kind + bundle).inserted else { return nil }
            return HWField(item.kind, bundle)
        }
        return HWGroup("关联驱动 · IOService", list)
    }

    static func diskInfo(_ name: String) -> DiskMap {
        guard name.range(of: #"^disk[0-9]+$"#, options: .regularExpression) != nil,
              let data = runCommand("/usr/sbin/diskutil", ["info", "-plist", name], timeout: 5),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? DiskMap,
              text(info["DeviceIdentifier"]) == name else { return [:] }
        return info
    }

    static func smart(_ info: DiskMap, nvme: Bool) -> HWGroup {
        let status = text(info["SMARTStatus"])
        var result = [HWField("S.M.A.R.T. 状态", status == "Verified" ? "已通过 (Verified)" : status)]
        guard nvme, let smart = info["SMARTDeviceSpecificKeysMayVaryNotGuaranteed"] as? DiskMap else {
            return HWGroup("健康信息 · diskutil", result)
        }
        // NVMe SMART / Health Information log. The data unit counters are in
        // thousands of 512-byte units. Only convert counters that fit UInt64.
        if let k = number(smart["TEMPERATURE"]), (200...500).contains(k) {
            result.append(HWField("综合温度", String(format: "%.1f °C  (%.0f K)", Double(k) - 273.15, Double(k))))
        }
        for (key, label) in [("PERCENTAGE_USED","预计寿命已用"), ("AVAILABLE_SPARE","可用备用空间"), ("AVAILABLE_SPARE_THRESHOLD","备用空间阈值")] {
            if let n = number(smart[key]) { result.append(HWField(label, "\(n)%")) }
        }
        for (key, label, unit) in [
            ("DATA_UNITS_READ", "累计主机读取", "data"), ("DATA_UNITS_WRITTEN", "累计主机写入", "data"),
            ("POWER_ON_HOURS", "通电时间", " h"), ("POWER_CYCLES", "通电次数", ""),
            ("UNSAFE_SHUTDOWNS","非正常关机计数",""), ("MEDIA_ERRORS", "介质错误",""),
            ("NUM_ERROR_INFO_LOG_ENTRIES","错误日志条目",""), ("HOST_READ_COMMANDS","主机读取命令",""),
            ("HOST_WRITE_COMMANDS","主机写入命令",""), ("CONTROLLER_BUSY_TIME","控制器忙碌时间"," min")
        ] {
            guard let n = number(smart[key + "_0"]), (number(smart[key + "_1"]) ?? 0) == 0 else { continue }
            if unit == "data" {
                if n > 0 && n <= UInt64.max / 512_000 {
                    result.append(HWField(label, "约 " + bytes(n * 512_000, short: true) + "  (\(n) DU)"))
                }
            } else { result.append(HWField(label, "\(n)" + unit)) }
        }
        result.append(HWField("计数说明", "控制器报告的累计值，1 DU = 512,000 B。寿命百分比为厂商估计。"))
        return HWGroup("NVMe 健康信息 · diskutil", result)
    }

    static func apfsUsage() -> [DiskMap] {
        guard let data = runCommand("/usr/sbin/diskutil", ["apfs", "list", "-plist"], timeout: 6),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? DiskMap else { return [] }
        return info["Containers"] as? [DiskMap] ?? []
    }

    static func partition(_ part: Entry, apfs: [DiskMap]) -> HWNode {
        let p = part.properties
        let map = ["7C3457EF-0000-11AA-AA11-00306543ECAC":"Apple APFS",
                   "69646961-6700-11AA-AA11-00306543ECAC":"Apple APFS ISC",
                   "52637672-7900-11AA-AA11-00306543ECAC":"Apple APFS Recovery",
                   "C12A7328-F81F-11D2-BA4B-00A0C93EC93B":"EFI"]
        let code = text(p["Content"])
        let bsd = text(p["BSD Name"])
        var groups = [HWGroup("物理分区", [
            HWField("设备标识", bsd), HWField("容量", bytes(p["Size"])), HWField("分区类型", code),
            HWField("起始偏移", bytes(p["Base"])), HWField("名称", part.name, sensitive: true),
            HWField("分区 UUID", text(p["UUID"]), sensitive: true)
        ] + fields(p, [("Writable","可写"), ("Preferred Block Size","首选块大小 (B)")]))]
        for scheme in part.children where scheme.kind == "AppleAPFSContainerScheme" {
            for media in scheme.children where media.kind == "AppleAPFSMedia" {
                let reference = text(media.properties["BSD Name"])
                let usage = apfs.first { record in
                    let stores = record["PhysicalStores"] as? [DiskMap] ?? []
                    return !bsd.isEmpty && text(record["ContainerReference"]) == reference && stores.contains { text($0["DeviceIdentifier"]) == bsd }
                } ?? [:]
                var volumeFields = [HWField("容器", reference), HWField("共享容量", bytes(media.properties["Size"]))]
                if let total = number(usage["CapacityCeiling"]), let free = number(usage["CapacityFree"]), total >= free {
                    volumeFields += [HWField("容器已用", bytes(total - free)), HWField("容器可用", bytes(free))]
                }
                let volumeStats = usage["Volumes"] as? [DiskMap] ?? []
                for container in media.children where container.kind == "AppleAPFSContainer" {
                    for volume in container.children where volume.kind == "AppleAPFSVolume" {
                        let v = volume.properties
                        let disk = text(v["BSD Name"])
                        let stat = volumeStats.first { text($0["DeviceIdentifier"]) == disk } ?? [:]
                        let used = bytes(stat["CapacityInUse"], short: true)
                        let summary = [text(v["Role"]), text(v["Status"]), used.isEmpty ? "" : "已用 " + used].filter { !$0.isEmpty }.joined(separator: " · ")
                        volumeFields.append(HWField(disk, summary))
                        volumeFields.append(HWField(disk + " 卷名", volume.baseName, sensitive: true))
                    }
                }
                groups.append(HWGroup("APFS 容器与卷", volumeFields))
            }
        }
        let label = map[code.uppercased()] ?? (UUID(uuidString: code) == nil ? code : "GPT 分区")
        return HWNode(bsd.isEmpty ? "物理分区" : bsd, subtitle: label, icon: "square.split.2x1", badge: bytes(p["Size"], short: true), groups: valid(groups))
    }

    // Stop before a USB-to-storage bridge. Its upstream xHCI controller may
    // itself be a tunneled PCI device, but the disk is still a USB disk.
    static func ancestors(of disk: Entry) -> [Entry] {
        var result: [Entry] = []
        var cursor = disk.parent
        while let item = cursor, result.count < 32 {
            result.append(item)
            if item.isService("IOPCIDevice") || item.isService("IOUSBHostDevice") ||
                item.isService("IOUSBDevice") || item.kind == "AppleARMIODevice" { break }
            cursor = item.parent
        }
        return result
    }

    // Keep binary NAND IDs byte-for-byte, even when an ID happens to
    // be printable ASCII (e.g. 0x2C). Never decode NVMe VID as a NAND ID.
    static func flashIdentity(_ nand: DiskMap) -> [HWField] {
        func raw(_ value: Any?) -> String {
            if let bytes = value as? Data {
                return bytes.map { String(format:"%02X", $0) }.joined(separator:" ")
            }
            if let list = value as? [Any] { return list.map(raw).joined(separator:" · ") }
            return text(value)
        }
        let maker = firstText(nand["vendor-name"],nand["manufacturer-name"],nand["Manufacturer"])
        let value = nand["manufacturer-id"]
        var rows = [HWField("闪存厂商",maker), HWField("NAND 名称",text(nand["nand-marketing-name"])),
                    HWField("芯片 ID",raw(nand["chip-id"])), HWField("闪存厂商 ID 原值",raw(value))]
        let names: [UInt64:String] = [0x2c:"Micron",0x45:"SanDisk",0x89:"Intel",
                                     0x98:"Toshiba / Kioxia",0xad:"SK hynix",0xec:"Samsung"]
        if maker.isEmpty, !(value is NSNumber && CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()),
           (value as? Data)?.count ?? 1 == 1, let code = number(value), let label = names[code] {
            rows.append(HWField("NAND 候选厂商",label + "（仅按单字节 ID 推测）"))
        }
        return rows.filter { !$0.value.isEmpty }
    }

    static func block(_ disk: Entry, profiles: [DiskMap], cardInfo: [DiskMap], apfs: [DiskMap]) -> HWNode? {
        let p = disk.properties
        let proto = p["Protocol Characteristics"] as? DiskMap ?? [:]
        let device = p["Device Characteristics"] as? DiskMap ?? [:]
        let bus = firstText(proto["Physical Interconnect"], p["Physical Interconnect"])
        if bus == "Virtual Interface" || disk.kind.contains("DiskImage") { return nil }
        let ancestors = ancestors(of: disk)
        let controller = ancestors.first {
            $0.isService("IONVMeController") || $0.kind.contains("NVMeController") ||
            $0.kind.contains("AHCIBlockStorage") || $0.properties["NVMe Revision Supported"] != nil ||
            $0.properties["Controller Characteristics"] != nil
        }
        let parent = controller?.properties ?? [:]
        let nand = parent["Controller Characteristics"] as? DiskMap ?? [:]
        let feature = p["IOStorageFeatures"] as? DiskMap ?? [:]
        let usb = ancestors.first { $0.isService("IOUSBHostDevice") || $0.isService("IOUSBDevice") }
        let sd = ancestors.first { $0.isService("AppleSDXCSlot") || $0.properties["PortTypeDescription"] as? String == "SD Card" }
        let pci = ancestors.first { $0.isService("IOPCIDevice") }
        let layer = disk.children.first { $0.isService("IOBlockStorageDriver") }
        let media = (layer ?? disk).children.first { $0.isService("IOMedia") }
        let m = media?.properties ?? [:]
        let bsd = text(m["BSD Name"])
        let info = diskInfo(bsd)
        let location = firstText(proto["Physical Interconnect Location"], p["Physical Interconnect Location"], parent["Physical Interconnect Location"])
        let position = ["Internal":"内置", "External":"外接"][location] ?? ((info["Internal"] as? Bool).map { $0 ? "内置" : "外接" } ?? location)
        let interconnect = firstText(bus, parent["Physical Interconnect"], info["BusProtocol"])
        let nvme = usb == nil && (disk.kind.contains("NVMe") || controller?.isService("IONVMeController") == true ||
            parent["NVMe Revision Supported"] != nil || p["NVMe SMART Capable"] != nil ||
            number(pci?.properties["class-code"]) == 0x010802)
        let serial = firstText(parent["Serial Number"], device["Serial Number"], nand["controller-unique-id"])
        let model = firstText(parent["Model Number"], device["Product Name"], info["MediaName"])
        let matches = profiles.filter {
            guard nvme else { return false }
            if !bsd.isEmpty, !text($0["bsd_name"]).isEmpty { return text($0["bsd_name"]) == bsd }
            if !serial.isEmpty { return text($0["device_serial"]) == serial }
            return !model.isEmpty && text($0["device_model"]) == model
        }
        let profile = matches.count == 1 ? matches[0] : [:]
        let lun = text(proto["SCSI Logical Unit Number"])
        var itemName = model
        if sd != nil && media == nil { itemName = position + " SD 读卡器" }
        if let u = usb?.properties, media == nil { itemName = firstText(u["USB Product Name"], model) }
        let title = (itemName.isEmpty ? disk.name : itemName) + (lun.isEmpty ? "" : " · LUN " + lun)
        var groups: [HWGroup] = []
        var transport = [HWField("连接位置", position), HWField("物理互连", interconnect), HWField("逻辑单元号", lun)]
        var speed = ""
        if let u = usb?.properties {
            if let bps = number(u["UsbLinkSpeed"]), bps > 0 {
                speed = String(format: "%.4g ", Double(bps) / (bps >= 1_000_000_000 ? 1e9 : 1e6)) + (bps >= 1_000_000_000 ? "Gb/s" : "Mb/s")
            } else if let code = number(u["USBSpeed"]) {
                speed = [1:"12 Mb/s", 2:"1.5 Mb/s", 3:"480 Mb/s", 4:"5 Gb/s", 5:"10 Gb/s", 6:"20 Gb/s"][code] ?? ""
            } else if let code = number(u["Device Speed"]) {
                speed = [0:"1.5 Mb/s", 1:"12 Mb/s", 2:"480 Mb/s", 3:"5 Gb/s", 4:"10 Gb/s", 5:"20 Gb/s"][code] ?? ""
            }
            transport += [HWField("USB 连接速率", speed), HWField("USB 名称", text(u["USB Product Name"])),
                          HWField("USB 厂商", text(u["USB Vendor Name"])), HWField("VID", hex(u["idVendor"])),
                          HWField("PID", hex(u["idProduct"])), HWField("位置 ID", hex(u["locationID"], 8))]
            transport += HardwareVendors.fields(.usb, id: u["idVendor"], label: "USB VID 持有者")
            if let interface = ancestors.first(where: { $0.kind == "IOUSBHostInterface" }) {
                let code = hex(interface.properties["bInterfaceProtocol"], 2)
                transport.append(HWField("传输协议", ["0x50":"Bulk-Only Transport (0x50)", "0x62":"UAS (0x62)"][code] ?? code))
            }
        }
        if let pci {
            transport += pciIdentity(pci.properties) + linkFields(pci.properties)
            transport += fields(pci.properties, [("AAPL,slot-name","PCI 插槽"), ("IOPCITunnelled","PCI 隧道设备"), ("Thunderbolt Path","雷电注册路径")])
            speed = pcie(pci.properties["IOPCIExpressLinkStatus"], compact: true)
        }
        if !text(profile["link_speed"]).isEmpty { transport.append(HWField("报告链路速率", text(profile["link_speed"]))) }
        if !text(profile["link_width"]).isEmpty { transport.append(HWField("报告链路宽度", text(profile["link_width"]))) }
        if speed.isEmpty && text(profile["link_speed"]).isEmpty && pci == nil {
            transport.append(HWField("接口速率", "系统未报告协商速率"))
        }
        if let slot = sd?.properties {
            transport += fields(slot, [("Card Present", "已插卡"), ("Host Supports UHS-II", "主机支持 UHS-II"), ("ConnectionActive","连接活跃"), ("PortNumber", "端口号"), ("Bus Voltage","总线电压 (mV)"), ("TransportsActive","活动传输协议")])
            if let pci, let deviceID = number(pci.properties["device-id"]), let vendorID = number(pci.properties["vendor-id"]) {
                let cards = cardInfo.filter {
                    number($0["spcardreader_device-id"]) == deviceID && number($0["spcardreader_vendor-id"]) == vendorID
                }
                if cards.count == 1, let card = cards.first {
                    transport += fields(card, [("spcardreader_link-speed","系统报告速率"), ("spcardreader_link-width","系统报告通道")])
                }
            }
        }
        let mediumState = media != nil ? "已识别介质" : ((sd?.properties["Card Present"] as? Bool) == false ? "未插卡" : "未发现介质")
        let capacity = bytes(m["Size"], short: true)
        groups.append(HWGroup("设备与介质", [
            HWField("介质状态", mediumState), HWField("物理磁盘", bsd), HWField("容量", bytes(m["Size"])),
            HWField("设备型号", model), HWField("厂商", firstText(parent["Vendor Name"],device["Vendor Name"],parent["Manufacturer"],device["Manufacturer"],profile["device_vendor"])),
            HWField("固件版本", text(parent["Firmware Revision"] ?? device["Product Revision Level"] ?? profile["device_revision"])),
            HWField("序列号", serial, sensitive: true),
            HWField("分区表", text(m["Content"])), HWField("固态存储", text(info["SolidState"])),
            HWField("TRIM", text(profile["spnvme_trim_support"])), HWField("支持 Unmap", text(feature["Unmap"])),
            HWField("支持 NVMe SMART", text(p["NVMe SMART Capable"])), HWField("S.M.A.R.T.", media != nil && info["SMARTStatus"] == nil ? "系统未返回状态" : "")
        ] + fields(m, [("Removable","可移除介质"), ("Ejectable","可推出"), ("Writable","可写")])))
        groups.append(smart(info, nvme: nvme))
        groups.append(HWGroup("接口与链路", transport))
        groups.append(HWGroup("控制器与闪存", [
            HWField("控制器类", controller?.kind ?? ""), HWField("芯片组", text(parent["Chipset Name"])),
            HWField("NVMe 版本", text(parent["NVMe Revision Supported"])), HWField("NAND 状态", text(parent["AppleNANDStatus"])),
            HWField("控制器报告容量", bytes(nand["capacity"]))
        ] + flashIdentity(nand) + fields(nand, [("default-bits-per-cell","默认每单元位数"), ("num-bus","总线数量"), ("dies-per-bus","各总线 Die 数"), ("page-size","页大小 (B)"), ("sec-per-page","每页扇区"), ("Encryption Type","控制器加密类型"), ("msp-version","MSP 版本")])))
        let stats = layer?.properties["Statistics"] as? DiskMap ?? [:]
        if media != nil {
            groups.append(HWGroup("块设备统计 · 驱动本次运行累计", [
                HWField("已读", bytes(stats["Bytes (Read)"])), HWField("已写", bytes(stats["Bytes (Write)"]))
            ] + fields(stats, [("Operations (Read)","读操作"), ("Operations (Write)","写操作"), ("Errors (Read)","读错误"), ("Errors (Write)","写错误"), ("Retries (Read)","读重试"), ("Retries (Write)","写重试")])))
        }
        groups.append(HWGroup("I/O 参数", [
            HWField("块设备类", disk.kind), HWField("注册表 ID", hex(disk.id, 8)),
            HWField("单次最大读取", bytes(p["IOMaximumByteCountRead"])), HWField("单次最大写入", bytes(p["IOMaximumByteCountWrite"]))
        ] + fields(p, [("Logical Block Size","逻辑块 (B)"), ("Physical Block Size","物理块 (B)"), ("NamespaceID","命名空间 ID"), ("ThermalThrottlingSupported","支持温控限速"), ("IOMaximumBlockCountRead","最大读块数"), ("IOMaximumBlockCountWrite","最大写块数")])))
        groups.append(driver(ancestors.reversed() + [disk] + [layer].compactMap { $0 }))
        let partitions = (media?.children ?? []).filter { $0.kind.contains("PartitionScheme") }
            .flatMap { $0.children }.filter { $0.isService("IOMedia") }.map { partition($0, apfs: apfs) }
        let summary = [position, nvme ? "NVMe" : "", interconnect, bsd, !speed.isEmpty && media == nil ? mediumState : "", media != nil ? speed : ""].filter { !$0.isEmpty }.joined(separator: " · ")
        let icon = sd != nil ? "sdcard" : (position == "内置" ? "internaldrive" : "externaldrive")
        return HWNode(title, subtitle: summary, icon: icon,
                      badge: !capacity.isEmpty ? capacity : (speed.isEmpty ? mediumState : speed), groups: valid(groups), children: partitions)
    }

    static func pciIdentity(_ props: DiskMap) -> [HWField] {
        var identity = [HWField("PCI 厂商 ID", hex(props["vendor-id"])), HWField("PCI 设备 ID", hex(props["device-id"])),
         HWField("修订 ID", hex(props["revision-id"], 2)),
         HWField("子系统厂商 ID", hex(props["subsystem-vendor-id"])), HWField("子系统 ID", hex(props["subsystem-id"])),
         HWField("类别代码", hex(props["class-code"], 6))]
        identity += HardwareVendors.fields(.pci, id: props["vendor-id"], label: "PCI 厂商 ID 持有者")
        identity += HardwareVendors.fields(.pci, id: props["subsystem-vendor-id"], label: "子系统厂商 ID 持有者")
        return identity + fields(props, [("vendor-name","设备报告的厂商"),("manufacturer","制造商"),("model","设备型号"), ("Chipset Name","芯片组"), ("Model Number","型号编号"), ("IOName","IOName"), ("compatible","兼容标识")])
    }
    // PCIe Link Status and Link Capabilities: bits 3:0 speed, 9:4 width.
    static func pcie(_ raw: Any?, compact: Bool = false) -> String {
        guard let value = number(raw) else { return "" }
        let n = Int(value & 0xf), lanes = Int((value >> 4) & 0x3f)
        let speed = ["", "2.5", "5", "8", "16", "32", "64"]
        guard n > 0, n < speed.count, [1, 2, 4, 8, 12, 16, 32].contains(lanes) else { return "" }
        return (compact ? "" : "PCIe Gen \(n) · ") + speed[n] + " GT/s ×\(lanes)"
    }
    static func linkFields(_ p: DiskMap) -> [HWField] {
        let status = p["IOPCIExpressLinkStatus"]
        let cap = p["IOPCIExpressLinkCapabilities"]
        guard status != nil || cap != nil else { return [] }
        let speed = pcie(status)
        return [HWField("报告链路", speed.isEmpty ? "未报告有效协商值" : speed),
                HWField("端点能力", pcie(cap)), HWField("链路状态寄存器", hex(status)), HWField("链路能力寄存器", hex(cap, 8))]
    }
    static func pci() -> HWNode? {
        let all = Entry.matching("IOPCIDevice").filter { $0.id != 0 }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard !all.isEmpty else { return nil }
        let known = Set(all.map { $0.id })
        var relations: [UInt64: [Entry]] = [:]
        for item in all {
            var next = item.parent
            var owner: UInt64 = 0
            for _ in 0..<12 {
                guard let entry = next else { break }
                if known.contains(entry.id) { owner = entry.id; break }
                next = entry.parent
            }
            relations[owner, default: []].append(item)
        }
        func node(_ item: Entry) -> HWNode {
            let p = item.properties
            let bridge = (number(p["class-code"]) ?? 0) >> 8 == 0x0604
            let id = [hex(p["vendor-id"]), hex(p["device-id"])].filter { !$0.isEmpty }.map { String($0.dropFirst(2)) }.joined(separator: ":")
            let label = firstText(p["model"], p["Chipset Name"], p["Model Number"])
            let title = (label.isEmpty ? "" : label + " · ") + item.name
            let link = pcie(p["IOPCIExpressLinkStatus"], compact: true)
            let tb = p["Thunderbolt Path"] != nil || (p["IOPCITunnelled"] as? Bool) == true
            let detail = [tb ? "雷电路径" : "", bridge ? "PCI 桥" : "PCI 设备", id].filter { !$0.isEmpty }.joined(separator: " · ")
            let socket = [HWField("上游服务", item.parent?.name ?? ""), HWField("注册表 ID", hex(item.id, 8)),
                          HWField("隧道端点厂商 ID", hex(p["Tunnel Endpoint Device Vendor ID"])),
                          HWField("隧道端点型号 ID", hex(p["Tunnel Endpoint Device Model ID"])),
                          HWField("隧道端点 GUID", text(p["Tunnel Endpoint GUID"]), sensitive: true)]
            let groups = valid([HWGroup("PCI 标识", pciIdentity(p) + fields(p, [("AAPL,slot-name","插槽")])),
                                HWGroup("PCIe 链路", linkFields(p) + [HWField("说明", tb ? "此值为 PCIe 桥或端点报告值。雷电线缆速率请查看雷电拓扑。" : "GT/s 为单通道每秒传输次数，× 后为通道数。")]),
                                HWGroup("注册信息", socket + fields(p, [("IOPCIConfigured","已配置"), ("IOPCIMSIMode","MSI 模式"), ("IOPCITunnelled","隧道设备"), ("Thunderbolt Path","雷电注册路径")])),
                                driver([item.parent].compactMap { $0 } + item.children)])
            return HWNode(title, subtitle: detail, icon: bridge ? "point.3.connected.trianglepath.dotted" : "cpu", badge: link, groups: groups,
                          children: (relations[item.id] ?? []).map(node))
        }
        let roots = (relations[0] ?? []).map(node)
        return HWNode("PCIe 设备树", subtitle: "\(roots.count) 个根节点 · \(all.count) 个设备与桥", icon: "point.3.connected.trianglepath.dotted", badge: "\(all.count)",
                      groups: valid([HWGroup("PCIe 总线", [HWField("根节点数", "\(roots.count)"), HWField("设备与桥", "\(all.count)"),
                        HWField("来源", "IORegistry · IOPCIDevice。厂商 ID 持有者来自 macOS 或离线对照表，可能与设备品牌或芯片制造商不同。"),
                        HWField("读数说明", "GT/s 代表单通道传输率，× 后为通道数。多个 PCI 功能可以共用芯片。雷电隧道中桥接器报告的 PCIe 值不能用于推算外部线缆带宽。")]),
                        HWGroup("根节点及下游端口", roots.map { HWField($0.title, $0.badge.isEmpty ? "未报告有效协商值" : $0.badge) })]), children: roots)
    }

    static func serialBuses() -> [HWNode] {
        var seen: Set<UInt64> = []
        var found: [(String, Entry, [Entry])] = []
        for (bus, type) in [("I²C", "AppleARMIICDevice"), ("QSPI", "AppleARMQuadSPIDevice"), ("SPI", "AppleARMSPIDevice")] {
            let devices = Entry.matching(type).filter { seen.insert($0.id).inserted }
            var groups: [UInt64: [Entry]] = [:]
            for device in devices {
                guard let parent = device.parent else { continue }
                groups[parent.id, default: []].append(device)
            }
            for members in groups.values {
                guard let controller = members.first?.parent else { continue }
                found.append((bus, controller, members))
            }
        }
        return ["I²C", "SPI", "QSPI"].compactMap { bus in
            let controllers = found.filter { $0.0 == bus }
            guard !controllers.isEmpty else { return nil }
            var nodes: [HWNode] = []
            for (_, controller, devices) in controllers {
                let busName = controller.parent?.name ?? controller.name
                for item in devices {
                    let p = item.properties
                    let compatible = text(p["compatible"])
                    let freq = number(p["spi-frequency"]).map { String(format: "%.4g MHz", Double($0) / 1e6) } ?? ""
                    let data = [HWField("总线节点", busName), HWField("设备名称", item.name),
                                HWField("设备类", item.kind), HWField("注册表 ID", hex(item.id, 8)),
                                HWField("SPI 配置频率", freq), HWField("控制器类", controller.kind)]
                    let labels = [("compatible","兼容标识"), ("device_type","设备类型"), ("device-id","设备 ID"), ("firmware-ver","固件原始值"), ("reg","reg 原始字节")]
                    nodes.append(HWNode(item.name, subtitle: [busName, compatible].filter { !$0.isEmpty }.joined(separator: " · "), icon: "cpu", badge: freq,
                                        groups: valid([HWGroup("内部总线", data + fields(p, labels)), driver([controller] + item.children)])))
                }
            }
            nodes.sort { ($0.subtitle + $0.title).localizedStandardCompare($1.subtitle + $1.title) == .orderedAscending }
            let summary = controllers.map { HWField($0.1.parent?.name ?? $0.1.name, $0.1.kind + " · \($0.2.count) 个设备") }.sorted { $0.name < $1.name }
            return HWNode("\(bus) 内部总线", subtitle: "\(controllers.count) 个控制器 · \(nodes.count) 个设备", icon: "cable.connector", badge: "\(nodes.count)", groups: [HWGroup("已发现设备的控制器", summary)], children: nodes)
        }
    }
}

func collectStorage() -> [HWNode] {
    let profiles = profiler("SPNVMeDataType", timeout: 8).flatMap { $0["_items"] as? [DiskMap] ?? [] }
    let card = profiler("SPCardReaderDataType", timeout: 6)
    let apfs = StorageScan.apfsUsage()
    var nodes = StorageEntry.matching("IOBlockStorageDevice").compactMap { StorageScan.block($0, profiles: profiles, cardInfo: card, apfs: apfs) }
    nodes.sort {
        let rank: (HWNode) -> Int = { $0.icon == "internaldrive" ? 0 : ($0.icon == "sdcard" ? 1 : 2) }
        return rank($0) == rank($1) ? $0.title.localizedStandardCompare($1.title) == .orderedAscending : rank($0) < rank($1)
    }
    if let pci = StorageScan.pci() { nodes.append(pci) }
    return nodes + StorageScan.serialBuses()
}

// A disk is identified by its live IOBlockStorageDevice, not a re-usable
// BSD disk number or a model that may occur in several enclosures.
struct TBPCIDisk {
    let blockID: String
    let bsd: String
    let model: String
    let capacity: String
    let nvme: Bool
    let link: String
    let driver: String

    var node: HWNode {
        let bus = nvme ? "NVMe" : "PCIe 存储"
        let fields = [HWField("物理磁盘", bsd), HWField("设备型号", model), HWField("容量", capacity),
                      HWField("存储接口", bus), HWField("PCIe 端点报告链路", link),
                      HWField("控制器驱动类", driver), HWField("块设备注册表 ID", blockID),
                      HWField("介质状态", "系统已识别物理磁盘。卷是否挂载请查看“存储与 PCIe”。")]
        return HWNode(model.isEmpty ? bsd : model, subtitle: [bus, bsd, link].filter { !$0.isEmpty }.joined(separator:" · "),
                      icon:"externaldrive", badge:capacity,
                      groups:[HWGroup("PCIe 存储介质", fields.filter { !$0.value.isEmpty })])
    }
}

// Walk from a block device to its nearest PCI function, then let the PCI
// collector follow bridge parents to the nearest external router. Do not
// require a mounted volume or a successful diskutil/system_profiler query.
func tbPCIPhysicalMedia() -> [UInt64: [TBPCIDisk]] {
    typealias S = StorageScan
    var byEndpoint = [UInt64: [TBPCIDisk]]()
    for disk in StorageEntry.matching("IOBlockStorageDevice") where disk.id != 0 {
        let proto = disk.properties["Protocol Characteristics"] as? DiskMap ?? [:]
        let bus = S.firstText(proto["Physical Interconnect"],disk.properties["Physical Interconnect"])
        guard !disk.kind.contains("DiskImage"), !["virtual interface","usb"].contains(bus.lowercased()) else { continue }
        let chain = S.ancestors(of:disk)
        guard let pci = chain.last, pci.isService("IOPCIDevice"), pci.id != 0,
              !chain.contains(where: { $0.isService("IOUSBHostInterface") || $0.isService("IOUSBInterface") }) else { continue }
        let driver = chain.first { $0.isService("IONVMeController") || $0.kind.contains("NVMeController") ||
            $0.properties["NVMe Revision Supported"] != nil || $0.kind.contains("AHCI") }
        let nvme = S.number(pci.properties["class-code"]) == 0x010802 ||
            driver?.isService("IONVMeController") == true || driver?.kind.contains("NVMe") == true || disk.kind.contains("NVMe")
        let device = disk.properties["Device Characteristics"] as? DiskMap ?? [:]
        let model = S.firstText(driver?.properties["Model Number"], device["Product Name"])
        let layer = disk.children.first { $0.isService("IOBlockStorageDriver") } ?? disk
        for medium in layer.children where medium.isService("IOMedia") {
            let m = medium.properties
            let name = S.text(m["BSD Name"])
            guard name.range(of: #"^disk[0-9]+$"#, options:.regularExpression) != nil,
                  m["Whole"] as? Bool != false, (S.number(m["Size"]) ?? 0) > 0 else { continue }
            let d = TBPCIDisk(blockID:S.hex(disk.id,8), bsd:name, model:model, capacity:S.bytes(m["Size"],short:true),
                              nvme:nvme, link:S.pcie(pci.properties["IOPCIExpressLinkStatus"],compact:true),
                              driver:driver?.kind ?? "")
            byEndpoint[pci.id, default:[]].append(d)
        }
    }
    return byEndpoint
}

#if DIAGNOSTICS
func verifyFlashIdentity() {
    let maker = StorageScan.flashIdentity(["manufacturer-id":Data([0x2c])])
    precondition(maker.first?.value == "2C" && maker.last?.value.contains("Micron") == true)
    let mixed = StorageScan.flashIdentity(["manufacturer-id":Data([0x2c,0xec])])
    precondition(mixed.count == 1 && mixed[0].value == "2C EC")
    let future = StorageScan.flashIdentity(["vendor-name":"Other Co","manufacturer-id":0xec])
    precondition(future.count == 2 && future.first?.value == "Other Co")
    let missing = StorageScan.flashIdentity(["manufacturer-id":0xff])
    precondition(missing.count == 1)
}
#endif
