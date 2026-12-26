// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation
import IOKit

// The same (read-only, lazily initialized) index also supplies USB and network details.
// Installed bundle versions may differ from the versions in the currently booted kernel.
private struct DriverPackage: Sendable {
    let path: String
    let name: String
    let version: String
    let build: String
    let executable: String
    var isDriverKit: Bool { path.hasSuffix(".dext") }

    static let installed: [String: DriverPackage] = {
        var result = [String: DriverPackage]()
        let fm = FileManager.default
        func scan(_ directory: String, depth: Int = 0) {
            guard depth < 4, let names = try? fm.contentsOfDirectory(atPath: directory) else { return }
            for item in names.sorted() where item.hasSuffix(".kext") || item.hasSuffix(".dext") {
                let root = directory + "/" + item
                let contents = root + "/Contents"
                let flat = root + "/Info.plist"
                let nested = contents + "/Info.plist"
                let paths = item.hasSuffix(".dext") ? [flat, nested] : [nested, flat]
                if let data = paths.lazy.compactMap({ try? Data(contentsOf: URL(fileURLWithPath: $0)) }).first,
                   let metadata = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String:Any],
                   let id = metadata["CFBundleIdentifier"] as? String, result[id] == nil {
                    result[id] = DriverPackage(
                        path: root,
                        name: metadata["CFBundleName"] as? String ?? String(item.dropLast(5)),
                        version: metadata["CFBundleShortVersionString"] as? String ?? "",
                        build: metadata["CFBundleVersion"] as? String ?? "",
                        executable: metadata["CFBundleExecutable"] as? String ?? "")
                }
                if item.hasSuffix(".kext") { scan(contents + "/PlugIns", depth: depth + 1) }
            }
        }
        scan("/System/Library/DriverExtensions")
        scan("/System/Library/Extensions")
        scan("/Library/Extensions")
        return result
    }()
}

func driverBundleVersion(_ bundleID: String) -> String? {
    guard let bundle = DriverPackage.installed[bundleID] else { return nil }
    return [bundle.version, bundle.build].first { !$0.isEmpty }
}

private typealias DriverEntry = io_registry_entry_t

private func driverProp(_ item: DriverEntry, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(item, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

private func driverText(_ item: DriverEntry, _ key: String) -> String? {
    let value = driverProp(item, key)
    if let s = value as? String, !s.isEmpty { return s }
    if let strings = value as? [String], !strings.isEmpty { return strings.joined(separator: " · ") }
    if let data = value as? Data, !data.isEmpty, data.count < 512 {
        let parts = data.split(separator: 0).compactMap { String(bytes: $0, encoding: .utf8) }
            .filter { !$0.isEmpty && $0.rangeOfCharacter(from: .controlCharacters) == nil }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
    }
    return nil
}

private func driverNumber(_ item: DriverEntry, _ key: String) -> UInt32? {
    let v = driverProp(item, key)
    if let n = v as? NSNumber { return n.uint32Value }
    if let data = v as? Data, (1...4).contains(data.count) {
        return data.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }
    return nil
}

private func driverName(_ item: DriverEntry, className: Bool = false) -> String {
    var buffer = [CChar](repeating: 0, count: 128)
    let status = className ? IOObjectGetClass(item, &buffer) : IORegistryEntryGetName(item, &buffer)
    guard status == KERN_SUCCESS else { return "" }
    return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

private func driverAncestor(_ item: DriverEntry, _ key: String) -> String? {
    let options = UInt32(kIORegistryIterateRecursively | kIORegistryIterateParents)
    return IORegistryEntrySearchCFProperty(item, kIOServicePlane, key as CFString, kCFAllocatorDefault, options) as? String
}

private func driverProvider(_ provider: DriverEntry) -> String {
    let cls = driverName(provider, className: true)
    // USB interface strings can contain a serial number. Prefer product name and interface number.
    let interface = cls.contains("USB") && cls.contains("Interface")
    var name = interface ? cls : driverName(provider)
    var parts = [String]()
    if cls.contains("USB") || cls.contains("HID") || cls.contains("SCSI") {
        let serial = driverAncestor(provider, "USB Serial Number")
        if let product = driverAncestor(provider, "USB Product Name"), product != serial {
            if interface { name = product }
            else if product != name { parts.append(product) }
        }
        if let serial, !serial.isEmpty, name.contains(serial) { name = cls }
        if let n = driverNumber(provider, "bInterfaceNumber") { parts.append("接口 \(n)") }
        if let v = driverNumber(provider, "idVendor"), let p = driverNumber(provider, "idProduct") {
            parts.append(String(format: "VID:PID %04X:%04X", v, p))
        }
        if let loc = driverNumber(provider, "locationID") { parts.append(String(format: "0x%08X", loc)) }
    } else if cls.contains("Thunderbolt") {
        if let port = driverNumber(provider, "Port Number") { parts.append("逻辑端口 \(port)") }
        if let desc = driverText(provider, "Description") { parts.append(desc) }
        var router: DriverEntry = 0
        if IORegistryEntryGetParentEntry(provider, kIOServicePlane, &router) == KERN_SUCCESS {
            defer { IOObjectRelease(router) }
            let routerClass = driverName(router, className: true)
            if routerClass.contains("ThunderboltSwitch") {
                parts.append(routerClass)
                if let id = driverNumber(router, "Router ID") { parts.append("路由器 \(id)") }
                if let vendor = driverText(router, "Device Vendor Name") { parts.append(vendor) }
                if let model = driverText(router, "Device Model Name"), model != "iOS" { parts.append(model) }
            }
        }
    } else if IOObjectConformsTo(provider, "IOMedia") != 0 || cls == "AppleAPFSVolume" || cls.contains("BluetoothDevice") {
        name = cls
        if let bsd = driverText(provider, "BSD Name") { parts.append(bsd) }
    }
    if let v = driverNumber(provider, "vendor-id"), let d = driverNumber(provider, "device-id") {
        parts.append(String(format: "厂商与设备 %04X:%04X", v, d))
    }
    if let compatible = driverText(provider, "compatible"), compatible != name { parts.append(compatible) }
    if let model = driverText(provider, "model"), model != name { parts.append(model) }
    return ([name] + parts).filter { !$0.isEmpty }.joined(separator: " · ")
}

private struct DriverBindings {
    var entries = [HWField: Int]()
    var instances = 0
    var classes = Set<String>()
    var userClasses = Set<String>()
    var servers = Set<String>()
    var providerClasses = Set<String>()
    var kernelIDs = Set<String>()
    var publishers = Set<String>()
    var matched = Set<String>()

    mutating func register(_ object: DriverEntry, id: String) {
        let ioClass = driverText(object, "IOClass") ?? driverName(object, className: true)
        let userClass = driverText(object, "IOUserClass")
        let providerClass = driverText(object, "IOProviderClass")
        classes.insert(ioClass)
        if let userClass { userClasses.insert(userClass) }
        if let providerClass { providerClasses.insert(providerClass) }
        if let s = driverText(object, "IOUserServerName") { servers.insert(s) }
        if let s = driverText(object, "CFBundleIdentifierKernel"), s != id { kernelIDs.insert(s) }
        if let s = driverText(object, "IOPersonalityPublisher"), s != id { publishers.insert(s) }
        if let s = driverText(object, "IONameMatched") { matched.insert(s) }
        instances += 1

        var parent: DriverEntry = 0
        guard IORegistryEntryGetParentEntry(object, kIOServicePlane, &parent) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(parent) }
        let provider = driverProvider(parent)
        if !provider.isEmpty { entries[HWField(userClass ?? ioClass, provider), default: 0] += 1 }
    }
}

private func driverRegistry() -> ([String: DriverBindings], Bool) {
    var iterator: io_iterator_t = 0
    guard IORegistryCreateIterator(mach_port_t(0), kIOServicePlane, UInt32(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else { return ([:], false) }
    defer { IOObjectRelease(iterator) }
    var best = [String: DriverBindings]()
    for _ in 0..<2 {
        var result = [String: DriverBindings]()
        var seen = Set<UInt64>()
        while true {
            let object = IOIteratorNext(iterator)
            if object == 0 { break }
            defer { IOObjectRelease(object) }
            guard let id = driverText(object, "CFBundleIdentifier") ?? driverText(object, "CFBundleIdentifierKernel"),
                  !id.isEmpty else { continue }
            var eid: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(object, &eid) == KERN_SUCCESS, !seen.insert(eid).inserted { continue }
            result[id, default: DriverBindings()].register(object, id: id)
        }
        if IOIteratorIsValid(iterator) != 0 { return (result, true) }
        if result.count > best.count { best = result }
        IOIteratorReset(iterator)
    }
    return (best, false)
}

private struct KernelModule {
    var index: Int
    var id: String
    var version: String
    var refCount: String
    var bytes: UInt64?
    var dependencies: [Int]

    static func loaded() -> [String: KernelModule] {
        // Some releases only provide the tabular form with column headings.
        guard let data = runCommand("/usr/bin/kmutil", ["showloaded", "--list-only"], timeout: 8)
                ?? runCommand("/usr/bin/kmutil", ["showloaded"], timeout: 8),
              let output = String(data: data, encoding: .utf8) else { return [:] }
        var result = [String: KernelModule]()
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 7, let index = Int(parts[0]), Int(parts[1]) != nil,
                  parts[6].first == "(", parts[6].last == ")" else { continue }
            let bytes = parts[3].hasPrefix("0x") ? UInt64(parts[3].dropFirst(2), radix: 16) : UInt64(parts[3])
            let id = String(parts[5])
            var deps = [Int]()
            if let start = line.firstIndex(of: "<"), let end = line.lastIndex(of: ">"), end > start {
                deps = line[line.index(after: start)..<end].split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
            }
            result[id] = KernelModule(index: index, id: id, version: String(parts[6].dropFirst().dropLast()),
                                       refCount: String(parts[1]), bytes: bytes, dependencies: deps)
        }
        return result
    }
}

private enum DriverFamily: String, CaseIterable {
    case bus = "USB 与雷电"
    case dext = "DriverKit 用户态驱动"
    case radio = "网络与蓝牙"
    case image = "图形与显示"
    case disk = "存储与文件系统"
    case media = "音频与输入设备"
    case other = "平台与其他 I/O 服务"
    case kernel = "其他已加载内核模块"

    var symbol: String {
        switch self {
        case .bus: return "bolt"
        case .dext: return "puzzlepiece"
        case .radio: return "network"
        case .image: return "display"
        case .disk: return "externaldrive"
        case .media: return "keyboard"
        case .other: return "cpu"
        case .kernel: return "memorychip"
        }
    }

    static func identify(_ id: String, bindings: DriverBindings?) -> DriverFamily {
        guard let bindings else { return .kernel }
        if !bindings.userClasses.isEmpty || DriverPackage.installed[id]?.isDriverKit == true { return .dext }
        // Use the observed bundle and service classes for grouping, independent of chip model.
        let name = ([id] + bindings.classes.sorted() + bindings.providerClasses.sorted()).joined(separator: " ").lowercased()
        if ["thunderbolt","usb","typec","type-c"].contains(where: name.contains) { return .bus }
        if ["network","bluetooth","ethernet","wlan","80211","wifi","skywalk"].contains(where: name.contains) { return .radio }
        if ["agx","graphic","dcp","dptx","gpu","display","hdmi","framebuffer","accelerator","iosurface"].contains(where: name.contains) { return .image }
        if ["nvme","storage","disk","filesystem","nand","scsi","sdxc","cardreader","apfs","hfs"].contains(where: name.contains) { return .disk }
        if ["audio","speaker","midi","hid","keyboard","mouse","multitouch","trackpad","topcase"].contains(where: name.contains) { return .media }
        return .other
    }
}

private func driverNode(_ id: String, family: DriverFamily, binding: DriverBindings?, module: KernelModule?, indices: [Int: String]) -> HWNode {
    let pkg = DriverPackage.installed[id]
    let basename = pkg.map { URL(fileURLWithPath: $0.path).deletingPathExtension().lastPathComponent }
    let name = [basename, pkg?.executable, pkg?.name, id.split(separator: ".").last.map(String.init)].compactMap { $0 }.first { !$0.isEmpty } ?? id
    var identity = [HWField("标识符", id)]
    if let binding { identity.append(HWField("I/O 服务实例", String(binding.instances))) }
    if let module { identity.append(HWField("内核已加载版本", module.version)) }
    if let pkg {
        if !pkg.name.isEmpty && pkg.name != name { identity.append(HWField("包名称", pkg.name)) }
        if let version = driverBundleVersion(id) { identity.append(HWField("已安装版本", version)) }
        if !pkg.build.isEmpty && !pkg.version.isEmpty && pkg.build != pkg.version {
            identity.append(HWField("构建版本", pkg.build))
        }
        if !pkg.executable.isEmpty { identity.append(HWField("可执行文件", pkg.executable)) }
        identity.append(HWField("驱动包路径", pkg.path))
    }
    var groups = [HWGroup("驱动与版本", identity)]
    if let binding {
        var attributes = [HWField]()
        let metadata: [(String, Set<String>)] = [
            ("驱动类 · IOClass", binding.classes),
            ("用户态类 · IOUserClass", binding.userClasses),
            ("用户态服务", binding.servers),
            ("提供者类", binding.providerClasses),
            ("匹配标识", binding.matched),
            ("内核侧标识符", binding.kernelIDs),
            ("匹配配置发布者", binding.publishers)
        ]
        for (label, names) in metadata where !names.isEmpty {
            attributes.append(HWField(label, names.sorted().joined(separator: "\n")))
        }
        if !attributes.isEmpty { groups.append(HWGroup("服务匹配", attributes)) }
        let rows = binding.entries.map { item, count in
            HWField(item.name, item.value + (count > 1 ? "  × \(count)" : ""))
        }.sorted { ($0.name, $0.value) < ($1.name, $1.value) }
        if !rows.isEmpty { groups.append(HWGroup("服务类与上游设备", rows)) }
    }
    if let module {
        var loaded = [HWField("加载序号", String(module.index)), HWField("引用计数", module.refCount)]
        if let bytes = module.bytes, bytes > 0 { loaded.append(HWField("加载大小", "\(bytes) B")) }
        let ids = module.dependencies.map { indices[$0] ?? "#\($0)" }
        if !ids.isEmpty { loaded.append(HWField("依赖模块", ids.joined(separator: "\n"))) }
        groups.append(HWGroup("内核加载信息", loaded))
    }
    return HWNode(name, subtitle: id, icon: family.symbol, badge: module?.version ?? driverBundleVersion(id) ?? "", groups: groups)
}

private func driverSystemExtensions() -> HWNode {
    let title = "系统扩展"
    let icon = "puzzlepiece"
    guard let data = runCommand("/usr/bin/systemextensionsctl", ["list"], timeout: 6),
          let output = String(data: data, encoding: .utf8), !output.isEmpty else {
        return HWNode(title, subtitle: "系统未返回可用列表", icon: icon,
                      groups: [HWGroup("系统扩展查询", [HWField("数据来源", "systemextensionsctl list"), HWField("状态", "未能读取，不代表没有扩展。")])])
    }
    let lines = output.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespaces) }
    var type = "系统扩展"
    var children = [HWNode]()
    var unparsed = [HWField]()
    let count = lines.first?.split(whereSeparator: \.isWhitespace).first.flatMap { Int($0) }
    for line in lines.dropFirst(count == nil ? 0 : 1) where !line.isEmpty {
        if line.hasPrefix("---") {
            type = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            continue
        }
        guard !line.lowercased().hasPrefix("enabled") else { continue }
        let parts = line.split(whereSeparator: \.isWhitespace).drop(while: { $0 == "*" })
        let tokens = Array(parts)
        guard tokens.count >= 3, tokens[1].contains("."), tokens[2].hasPrefix("(") else {
            unparsed.append(HWField(type, line))
            continue
        }
        let id = String(tokens[1])
        let desc = tokens.dropFirst(3).joined(separator: " ")
        let name = desc.split(separator: "[").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        let fields = [HWField("类型", type), HWField("团队 ID", String(tokens[0])), HWField("标识符", id),
                      HWField("版本与构建号", String(tokens[2]).trimmingCharacters(in: CharacterSet(charactersIn: "()"))),
                      HWField("系统记录", line)]
        children.append(HWNode(name.isEmpty ? id : name, subtitle: id, icon: icon, groups: [HWGroup("登记信息", fields)]))
    }
    let summary = count.map { "已登记 \($0) 个扩展" } ?? "系统登记列表"
    let status = HWField("状态", summary)
    let note = HWField("说明", "系统扩展登记列表与 I/O 注册表覆盖范围不同。内建的 DriverKit 驱动可在用户态驱动分组中查看。")
    return HWNode(title, subtitle: summary, icon: icon, groups: [HWGroup("systemextensionsctl list", [status, note] + unparsed)], children: children)
}

func collectDrivers() -> [HWNode] {
    let (bindings, complete) = driverRegistry()
    let modules = KernelModule.loaded()
    var indices = [Int: String]()
    for module in modules.values { indices[module.index] = module.id }
    let identifiers = Set(bindings.keys).union(modules.keys)
    var categorized = [DriverFamily: [HWNode]]()
    var counts = [DriverFamily: Int]()
    for id in identifiers.sorted() {
        let family = DriverFamily.identify(id, bindings: bindings[id])
        counts[family, default: 0] += bindings[id]?.instances ?? 0
        categorized[family, default: []].append(driverNode(id, family: family, binding: bindings[id], module: modules[id], indices: indices))
    }
    var overview = [HWField("I/O 注册表", "\(bindings.count) 个包标识符 · \(counts.values.reduce(0, +)) 个服务实例")]
    if !complete { overview.append(HWField("读取提示", "部分设备信息可能缺失，请等待设备稳定后刷新。")) }
    overview.append(HWField("内核加载列表", modules.isEmpty ? "当前环境未返回数据" : "\(modules.count) 个已加载模块"))
    overview.append(HWField("统计方式", "按驱动包标识符合并 I/O 服务及内核加载记录。同一驱动可绑定多个设备或提供多个服务。"))
    overview.append(HWField("版本来源", "内核加载版本来自 kmutil，已安装版本来自磁盘上的驱动包。版本徽标优先显示内核加载版本。"))
    var result = [HWNode]()
    for family in DriverFamily.allCases {
        guard let items = categorized[family] else { continue }
        let children = items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        let summary = family == .kernel ? "未关联到同名 I/O 服务" : "\(counts[family] ?? 0) 个服务实例"
        let fields = [HWField("此组记录", "\(items.count) 项 · " + summary),
                      HWField("查找方式", "展开分组查看详情，也可按设备名、驱动类名、标识符或芯片代号搜索。")]
        result.append(HWNode(family.rawValue, subtitle: summary, icon: family.symbol, badge: String(items.count),
                             groups: [HWGroup("分组信息", fields), HWGroup("全机驱动统计", overview)], children: children))
    }
    if result.isEmpty {
        result.append(HWNode("驱动列表不可用", subtitle: "请稍后刷新", icon: "exclamationmark.triangle", groups: [HWGroup("读取状态", overview)]))
    }
    result.append(driverSystemExtensions())
    return result
}
