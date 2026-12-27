// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation

// ID assignments are scoped to a registry. An ID holder may be the OEM, bridge
// supplier or board vendor. Never infer a chip model or replace a reported name.
enum HardwareVendors {
    enum Registry { case usb, pci, bluetooth, edid }

    // Decode the local System Information reporter's own vendor tokens. Tables
    // are optional and read once. Only accept records with an explicit PCI ID.
    private static let systemPCI: [String: (id: Int, name: String)] = {
        let root = "/System/Library/SystemProfiler/SPDisplaysReporter.spreporter/Contents/Resources/"
        var result = [String: (id: Int, name: String)]()
        for file in ["Localizable.loctable", "en.lproj/Localizable.strings", "English.lproj/Localizable.strings"] {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: root + file)),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let table = (plist["en"] ?? plist) as? [String: String] else { continue }
            for (token, value) in table where token.hasPrefix("sppci_vendor_") {
                guard let start = value.range(of: " (0x", options: .backwards), value.last == ")",
                      let id = UInt16(value[start.upperBound...].dropLast(), radix: 16), id != 0, id != 0xffff else { continue }
                let name = String(value[..<start.lowerBound])
                if !name.isEmpty { result[token.lowercased()] = (Int(id), name) }
            }
            if !result.isEmpty { break }
        }
        return result
    }()

    static func pciToken(_ token: String) -> String? {
        let key = token.lowercased()
        if let record = systemPCI[key] { return record.name }
        return ["sppci_vendor_apple": "Apple", "sppci_vendor_nvidia": "NVIDIA",
                "sppci_vendor_amd": "AMD", "sppci_vendor_intel": "Intel"][key]
    }

    // Apple ships some public constants as XML for language bindings. Read
    // only the enum families that explicitly carry a vendor or company ID.
    // Older IOBluetooth headers spell Identifier as "Identifer".
    private static func localIDs(_ framework: String, prefixes: [String]) -> [Int: String] {
        let root = "/System/Library/Frameworks/\(framework).framework/Resources/BridgeSupport/"
        for file in ["\(framework).arm64e.bridgesupport", "\(framework).bridgesupport"] {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: root + file)),
                  let xml = try? XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever),
                  let enums = xml.rootElement()?.elements(forName: "enum") else { continue }
            var result = [Int: String]()
            for item in enums {
                guard let symbol = item.attribute(forName: "name")?.stringValue,
                      let prefix = prefixes.first(where: { symbol.hasPrefix($0) }),
                      let value = (item.attribute(forName: "value64") ?? item.attribute(forName: "value"))?.stringValue,
                      let id = identifier(value), id != 0xffff else { continue }
                let name = String(symbol.dropFirst(prefix.count))
                if !name.isEmpty, result[id] == nil { result[id] = name }
            }
            if !result.isEmpty { return result }
        }
        return [:]
    }
    private static let systemUSB = localIDs("IOKit", prefixes: ["kIOUSBVendorID"])
    private static let systemBluetooth = localIDs("IOBluetooth", prefixes: ["kBluetoothCompanyIdentifer", "kBluetoothCompanyIdentifier"])

    // Offline fallbacks, deliberately independent of the host Mac model.
    private static let usb = [
        0x03f0: "HP", 0x0403: "FTDI", 0x041e: "Creative Technology", 0x0451: "Texas Instruments",
        0x045e: "Microsoft", 0x046d: "Logitech", 0x0483: "STMicroelectronics", 0x04a9: "Canon",
        0x04b4: "Cypress Semiconductor", 0x04b8: "Seiko Epson", 0x04c5: "Fujitsu",
        0x04d8: "Microchip Technology", 0x04e8: "Samsung Electronics", 0x054c: "Sony",
        0x056a: "Wacom", 0x057e: "Nintendo", 0x05ac: "Apple", 0x05c6: "Qualcomm",
        0x05e3: "Genesys Logic", 0x067b: "Prolific Technology", 0x0781: "SanDisk",
        0x0951: "Kingston Technology", 0x0955: "NVIDIA", 0x0a5c: "Broadcom", 0x0b05: "ASUSTeK",
        0x0b95: "ASIX Electronics", 0x0bc2: "Seagate", 0x0bda: "Realtek", 0x0d8c: "C-Media",
        0x0e8d: "MediaTek", 0x1004: "LG Electronics", 0x1058: "Western Digital",
        0x10c4: "Silicon Labs", 0x12d1: "Huawei", 0x152d: "JMicron", 0x1532: "Razer",
        0x174c: "ASMedia", 0x17e9: "DisplayLink", 0x17ef: "Lenovo", 0x18d1: "Google",
        0x1a40: "Terminus Technology", 0x1a86: "QinHeng Electronics", 0x1d6b: "Linux Foundation",
        0x1fc9: "NXP Semiconductors", 0x2109: "VIA Labs", 0x2357: "TP-Link", 0x2717: "Xiaomi",
        0x413c: "Dell", 0x8087: "Intel"
    ]

    private static let pci = [
        0x1002: "AMD", 0x1022: "AMD", 0x1028: "Dell", 0x103c: "HP", 0x1043: "ASUSTeK",
        0x104c: "Texas Instruments", 0x106b: "Apple", 0x10de: "NVIDIA", 0x10ec: "Realtek",
        0x1106: "VIA Technologies", 0x1179: "Toshiba", 0x11ab: "Marvell", 0x126f: "Silicon Motion",
        0x1344: "Micron Technology", 0x144d: "Samsung Electronics", 0x14c3: "MediaTek",
        0x14e4: "Broadcom", 0x15ad: "VMware", 0x15b7: "SanDisk / Western Digital",
        0x168c: "Qualcomm Atheros", 0x17aa: "Lenovo", 0x17cb: "Qualcomm", 0x1912: "Renesas",
        0x197b: "JMicron", 0x1987: "Phison Electronics", 0x1af4: "Red Hat", 0x1b21: "ASMedia",
        0x1b4b: "Marvell", 0x1b73: "Fresco Logic", 0x1c5c: "SK hynix", 0x1d6a: "Aquantia",
        0x1e0f: "Kioxia", 0x8086: "Intel"
    ]

    private static let bluetooth = [
        0x0000: "Ericsson", 0x0001: "Nokia", 0x0002: "Intel", 0x0004: "Toshiba", 0x0006: "Microsoft",
        0x000a: "Cambridge Silicon Radio", 0x000d: "Texas Instruments", 0x000f: "Broadcom",
        0x001d: "Qualcomm", 0x004c: "Apple", 0x0059: "Nordic Semiconductor",
        0x005d: "Realtek", 0x0075: "Samsung Electronics", 0x00e0: "Google"
    ]

    private static let displays = [
        "APP": "Apple", "DEL": "Dell", "SAM": "Samsung Electronics", "SDC": "Samsung Display",
        "GSM": "LG Electronics", "LGD": "LG Display", "AUO": "AU Optronics", "BOE": "BOE",
        "ACR": "Acer", "ACI": "ASUSTeK", "AUS": "ASUSTeK", "BNQ": "BenQ", "PHL": "Philips",
        "HWP": "Hewlett-Packard", "HPN": "HP", "LEN": "Lenovo", "SNY": "Sony",
        "VSC": "ViewSonic", "AOC": "AOC", "SHP": "Sharp", "CMN": "Chimei Innolux"
    ]

    // PCI registry values are little-endian, often zero extended to 32 bits.
    // EDID manufacturer codes use two bytes in network order.
    static func identifier(_ raw: Any?, bigEndian: Bool = false) -> Int? {
        if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            return UInt16(exactly: n.doubleValue).map(Int.init)
        }
        if let data = raw as? Data, data.count == 2 || (!bigEndian && data.count == 4) {
            let bytes = bigEndian ? Array(data) : Array(data.reversed())
            return UInt16(exactly: bytes.reduce(0) { ($0 << 8) | Int($1) }).map(Int.init)
        }
        guard let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let token = text.split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).first else { return nil }
        let hex = token.lowercased().hasPrefix("0x")
        return UInt16(hex ? token.dropFirst(2) : token, radix: hex ? 16 : 10).map(Int.init)
    }

    private static func pnpCode(_ id: Int) -> String? {
        guard id < 0x8000 else { return nil }
        let letters = [10, 5, 0].map { UInt8((id >> $0) & 31) }
        guard letters.allSatisfy({ (1...26).contains($0) }) else { return nil }
        return String(decoding: letters.map { $0 + 64 }, as: UTF8.self)
    }

    static func fields(_ registry: Registry, id raw: Any?, label: String) -> [HWField] {
        guard let id = identifier(raw, bigEndian: registry == .edid), id != 0xffff,
              id != 0 || registry == .bluetooth else { return [] }
        var rows = [HWField]()
        let owner: String?
        switch registry {
        case .usb, .bluetooth:
            let local = registry == .usb ? systemUSB[id] : systemBluetooth[id]
            if let local {
                let name = local.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
                return [HWField(label, name + "（macOS 枚举）")]
            }
            owner = registry == .usb ? usb[id] : bluetooth[id]
        case .pci:
            if let local = systemPCI.values.first(where: { $0.id == id }) {
                return [HWField(label, local.name + "（macOS）")]
            }
            owner = pci[id]
        case .edid:
            guard let code = pnpCode(id) else { return [] }
            rows.append(HWField("PnP 厂商代码", code))
            owner = displays[code]
        }
        if let owner { rows.append(HWField(label, owner + "（离线对照）")) }
        return rows
    }

    // A Bluetooth Device ID record may contain either a Bluetooth SIG company
    // identifier (source 1) or a USB-IF VID (source 2). No source, no guess.
    static func bluetoothFields(vendorID: Any?, source: Any?, companyID: Any? = nil) -> [HWField] {
        var rows = [HWField]()
        let company = identifier(companyID)
        if let company {
            rows.append(HWField("蓝牙公司 ID", String(format: "0x%04X", company)))
            rows += fields(.bluetooth, id: company, label: "蓝牙公司 ID 持有者")
        }
        guard let vendor = identifier(vendorID) else { return rows }
        switch identifier(source) {
        case 1:
            rows.append(HWField("厂商 ID 来源", "Bluetooth SIG"))
            if vendor != company { rows += fields(.bluetooth, id: vendor, label: "厂商 ID 持有者") }
        case 2:
            rows.append(HWField("厂商 ID 来源", "USB-IF"))
            rows += fields(.usb, id: vendor, label: "USB VID 持有者")
        default: break
        }
        return rows
    }
}

#if DIAGNOSTICS
func verifyHardwareVendors() {
    typealias V = HardwareVendors
    func name(_ registry: V.Registry, _ id: Any) -> String? {
        V.fields(registry, id: id, label: "owner").first { $0.name == "owner" }?.value
    }
    precondition(name(.usb, "0x05ac (Apple Inc.)")?.contains("Apple") == true)
    precondition(name(.pci, Data([0x6b, 0x10, 0, 0]))?.contains("Apple") == true)
    precondition(name(.pci, 0x144d)?.contains("Samsung") == true)
    precondition(name(.usb, 0x174c)?.contains("ASMedia") == true)
    precondition(name(.pci, 0x174c) == nil && name(.usb, 0x106b) == nil)
    precondition(name(.bluetooth, 0x004c)?.contains("Apple") == true)
    precondition(name(.bluetooth, 0)?.contains("Ericsson") == true && name(.usb, 0) == nil)
    precondition(name(.edid, Data([0x06, 0x10]))?.contains("Apple") == true)
    precondition(V.fields(.edid, id: 0x6b5a, label: "owner").first?.value == "ZZZ")
    precondition(V.fields(.edid, id: 0x8610, label: "owner").isEmpty)
    precondition(V.bluetoothFields(vendorID: 0x004c, source: nil).isEmpty)
    precondition(V.bluetoothFields(vendorID: 0x05ac, source: 2).last?.value.contains("Apple") == true)
    precondition(V.bluetoothFields(vendorID: 0xffff, source: 1).count == 1)
    precondition(V.pciToken("sppci_vendor_Apple") == "Apple" && V.pciToken("sppci_vendor_future") == nil)
    for bad in [true, -1, 0x105ac, 1452.5, "0x05ac0z", Data([0x6b, 0x10, 1, 0])] as [Any] {
        precondition(V.identifier(bad) == nil)
    }
}
#endif
