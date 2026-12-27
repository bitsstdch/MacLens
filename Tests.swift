// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import AppKit
import Foundation

private func verifyMath() {
    func item(_ t: Double, _ w: Double?, _ cpu: Double? = nil) -> PowerSample {
        var sample = PowerSample()
        sample.date = Date(timeIntervalSince1970:t)
        sample.system = w
        sample.source = w == nil ? "" : "test"
        sample.cpu = cpu
        return sample
    }
    let a = [item(0,10),item(2,20,4),item(6,30,6)]
    let one = PowerStats(a,.system,seconds:60)
    precondition(one.duration == 6 && abs((one.avg ?? 0) - 130.0/6) < 0.001)
    precondition(PowerStats(a,.system,seconds:2).avg == 27.5)
    precondition(abs((PowerStats(a,.cpu,seconds:60).avg ?? 0) - 32.0/6) < 0.001)
    precondition(PowerStats([item(0,10),item(5,nil),item(7,90)],.system,seconds:60).avg == nil)
    precondition(PowerStats([item(0,10),item(15,90)],.system,seconds:60).avg == nil)
    precondition(PowerStats([item(0,10),item(1,10),item(5,nil),item(6,30),item(8,30)],.system,seconds:60).duration == 3)
    precondition(PowerStats([], .system,seconds:60).avg == nil)
    let node = HWNode("Device",groups:[HWGroup("Info",[HWField("序列号","ABCD-secret-physical"),HWField("Driver","AppleUSBSerial"),HWField("型号标识","Display",sensitive:true),HWField("Device","Display adapter")])])
    let section = SectionData(.usb,[node])
    for format: ExportKind in [.json,.report] {
        let data = try! exportData(format,data:[.usb:section],samples:a,period:60)
        let text = String(decoding:data,as:UTF8.self)
        precondition(!text.contains("ABCD-secret-physical") && text.contains("AppleUSBSerial") && text.contains("Display adapter"))
    }
}
@MainActor func validate(_ window: NSWindow, _ store: Inventory, _ monitor: Monitor) {
    verifyCPUProfiles()
    verifyGPUProfiles()
    verifyMemoryProfiles()
    verifyHardwareVendors()
    verifyFlashIdentity()
    print("PASS memory and vendor namespaces")
    verifyTBPCIRecords()
    let testHost = verifyTBTopology()
    verifyCPUSupplement()
    verifyPowerEnergy()
    verifyCPUContinuity()
    verifyMath()
    verifyProfiles()
    let directory = URL(fileURLWithPath:FileManager.default.currentDirectoryPath).appendingPathComponent("build/preview")
    try! FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    window.setContentSize(NSSize(width:1200,height:820))
    window.appearance = NSAppearance(named:.aqua)
    window.alphaValue = 0
    window.orderBack(nil)
    func save(_ file: String) {
        guard let view = window.contentView else { fatalError("no view") }
        view.layoutSubtreeIfNeeded()
        let rect = view.bounds
        guard let image = view.bitmapImageRepForCachingDisplay(in:rect) else { fatalError("no bitmap") }
        view.cacheDisplay(in:rect,to:image)
        let cg = image.cgImage!
        let width = Int(rect.width), height = Int(rect.height)
        let context = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.interpolationQuality = .high
        context.draw(cg,in:rect)
        let data = NSBitmapImageRep(cgImage:context.makeImage()!).representation(using:.png,properties:[:])!
        try! data.write(to:directory.appendingPathComponent(file + ".png"))
        print("rendered \(file)  \(width) x \(height)")
    }
    Task { @MainActor in
        let deadline = Date().addingTimeInterval(45)
        while (!store.loading.isEmpty || monitor.series.count < 4) && Date() < deadline {
            try? await Task.sleep(nanoseconds:200_000_000)
        }
        precondition(store.loading.isEmpty)
        for area in Area.hardware {
            let list = store.all(area)
            let fields = list.flatMap { $0.node.groups }.reduce(0){ $0 + $1.fields.count }
            print("\(area.label)  \(list.count) nodes  \(fields) fields")
            precondition(Set(list.map(\.id)).count == list.count)
        }
        precondition(!store.all(.core).isEmpty && !monitor.series.isEmpty)
        for a: Area in [.usb,.thunderbolt,.network] {
            for d in store.all(a) {
                print("links", d.id, d.field("物理接口标识") ?? "-", store.links(for:d).map(\.id).joined(separator:","))
            }
        }
        print("Telemetry",monitor.series.count, monitor.last.source, monitor.stats(.system))
        print("CPU samples", monitor.series.map { $0.cpu ?? $0.cpuProcessEstimate ?? -1 }, monitor.last.cpuSource ?? "-")
        for d in store.all(.thunderbolt) {
            if let state = d.field("PCIe 状态") { print("PCIe report", d.node.badge, state) }
        }
        for area: Area in [.overview,.usb,.thunderbolt,.live,.core,.storage,.network,.peripherals,.drivers,.power] {
            store.go(area)
            try? await Task.sleep(nanoseconds:270_000_000)
            save(area.rawValue)
        }
        let roots = store.all(.core).filter { $0.depth == 0 }
        let cpu = roots.first { $0.node.title == "中央处理器 CPU" }
        precondition(cpu?.field("芯片型号") == roots.first?.field("芯片"))
        for (label,file) in [("中央处理器 CPU","cpu-info"),("图形处理器 GPU","gpu-info"),("内存","memory-info")] {
            guard let item = roots.first(where: { $0.node.title == label }) else { continue }
            print("SOC",label,item.node.subtitle,item.node.badge,item.field("CPU 家族代号") ?? item.field("GPU 架构 · MTLArchitecture") ?? "")
            store.go(.core,item)
            try? await Task.sleep(nanoseconds:320_000_000)
            save(file)
        }
        if let cluster = store.all(.core).first(where: { $0.field("设备树簇类型") != nil }) {
            store.go(.core,cluster)
            try? await Task.sleep(nanoseconds:300_000_000)
            save("cluster-info")
            for row in store.all(.core) where row.field("设备树簇类型") != nil {
                print("SOC",row.node.title,row.node.subtitle,row.node.children.count)
                precondition(row.node.badge == "\(row.node.children.count) 核")
            }
        }
        if let pci = store.all(.thunderbolt).first(where: { $0.field("传输节点 Active") != nil }) {
            store.go(.thunderbolt, pci)
            try? await Task.sleep(nanoseconds:250_000_000)
            save("pci-status")
        }
        if monitor.capabilities.available.contains(.cpuEstimate) || monitor.capabilities.available.contains(.cpu) {
            monitor.meter = monitor.last.cpuProcessEstimate != nil ? .cpuEstimate : .cpu
            store.go(.live)
            try? await Task.sleep(nanoseconds:250_000_000)
            save("cpu-power")
            monitor.meter = .system
        }
        if let ethernet = store.all(.usb).first(where:{$0.node.icon == "network"}) {
            store.go(.usb,ethernet)
            try? await Task.sleep(nanoseconds:300_000_000)
            save("ethernet")
        }
        store.query = store.all(.usb).first(where: { $0.depth > 0 })?.node.title ?? "CPU"
        try? await Task.sleep(nanoseconds:300_000_000)
        save("search")
        if let first = store.all(.drivers).first(where: { $0.depth > 0 && $0.field("标识符") != nil }) {
            store.go(.drivers,first)
            precondition(store.selected(in:.drivers)?.id == first.id)
            try? await Task.sleep(nanoseconds:350_000_000)
            save("deep")
        }
        window.setContentSize(NSSize(width:1030,height:645))
        window.appearance = NSAppearance(named:.darkAqua)
        for area: Area in [.overview,.usb,.live] {
            store.go(area)
            try? await Task.sleep(nanoseconds:350_000_000)
            save("narrow-"+area.rawValue)
        }
        monitor.pause()
        let count = monitor.series.count
        for format: ExportKind in [.json, .report, .csv] {
            let bytes = try! exportData(format,data:store.data,samples:monitor.series,period:monitor.period)
            print("export",format,bytes.count)
            if format == .json {
                let object = try! JSONSerialization.jsonObject(with:bytes) as! [String:Any]
                precondition((object["sections"] as? [Any])?.count == Area.hardware.count)
            }
        }
        precondition(monitor.series.count == count)
        monitor.pause()
        store.reload()
        while (!store.loading.isEmpty || monitor.series.count <= count) && Date() < deadline { try? await Task.sleep(nanoseconds:220_000_000) }
        print("refresh",store.loading.count,"pause/resume",count,monitor.series.count)
        precondition(store.loading.isEmpty && monitor.series.count > count)
        print("Available channels", monitor.capabilities.available.map(\.rawValue))
        monitor.pause()
        let epoch = Date()
        let testReadings = (0..<10).map { i in
            PowerSample(date:epoch.addingTimeInterval(Double(i)*2),system:Double(i % 3 + 7),source:"模拟输入",batteryInstalled:false)
        }
        monitor.simulate(testReadings)
        store.go(.live)
        try? await Task.sleep(nanoseconds:350_000_000)
        save("simulated-desktop")
        // Reuse the full NVMe fixture to exercise the UI and bidirectional
        // disk links, including a reused disk number after a reconnect.
        func drive(_ id: String) -> HWNode {
            HWNode("Test SSD", groups:[HWGroup("设备", [HWField("物理磁盘","disk7"),HWField("注册表 ID",id)])])
        }
        store.simulate(.thunderbolt,[testHost])
        store.simulate(.storage,[drive("0x00112233")])
        let slot = store.all(.thunderbolt).first { $0.field("传输节点 Active") != nil }!
        let disk = store.all(.storage)[0]
        precondition(store.links(for:slot).first?.id == disk.id)
        precondition(store.links(for:disk).first?.target.field("块设备注册表 ID") == "0x00112233")
        store.go(.thunderbolt,slot)
        try? await Task.sleep(nanoseconds:300_000_000)
        save("simulated-nvme")
        store.simulate(.storage,[drive("0x00334455")])
        precondition(!store.links(for:slot).contains { $0.target.area == .storage })
        print("PASS")
        NSApp.terminate(nil)
    }
}

private func verifyProfiles() {
    let store = Inventory()
    func meta(_ name:String, _ id:String) -> HWNode {
        HWNode(name, groups:[HWGroup("Controller",[HWField("物理接口标识",id)])])
    }
    let a = meta("Port A","Socket-A"), b = meta("Port B","Socket-B")
    let radio1 = HWNode("Adapter",groups:[HWGroup("Device",[HWField("位置 ID","0x100"),HWField("主机接口","Socket-A")])])
    let radio2 = HWNode("Adapter",groups:[HWGroup("Device",[HWField("位置 ID","0x200"),HWField("主机接口","Socket-B")])])
    let bus1 = HWNode("Bus",groups:a.groups,children:[radio1])
    let bus2 = HWNode("Bus",groups:b.groups,children:[radio2])
    let eth = HWNode("Ethernet",groups:[HWGroup("Device",[HWField("USB 位置 ID","0x200")])])
    store.simulate(.usb,[bus1,bus2])
    store.simulate(.network,[eth])
    store.simulate(.thunderbolt,[b,a])
    precondition(store.links(for:store.all(.usb)[1]).map(\.id) == ["thunderbolt/1"])
    precondition(store.links(for:store.all(.network)[0]).map(\.id) == ["usb/1/0"])
    store.go(.usb,store.all(.usb)[3])
    store.simulate(.usb,[bus2,bus1])
    precondition(store.selected(in:.usb)?.field("位置 ID") == "0x200")
    store.simulate(.usb,[bus2,bus2])
    precondition(store.links(for:store.all(.network)[0]).isEmpty)
    store.simulate(.usb,[])
    precondition(store.selected(in:.usb) == nil)
    let tablet = PowerSample(system: 15.2,input: 26,battery: 9.8,percent: 70,source:"A",batteryInstalled:true)
    let desktop = PowerSample(system: 36.0,source:"B",batteryInstalled:false)
    let hidden = PowerSample(source:"unavailable")
    precondition(TelemetryChannels([desktop]).available == [.system])
    precondition(!TelemetryChannels([desktop]).hasBattery)
    precondition(TelemetryChannels([tablet]).available == [.system,.input,.battery])
    precondition(TelemetryChannels([hidden]).available == [.system])
    precondition(PowerStats([hidden],.system,seconds:60).current == nil)
    let report = try! exportData(.report,data:[:],samples:[desktop],period:60)
    let text = String(decoding:report,as:UTF8.self)
    precondition(!text.contains("电池净功率") && !text.contains("TCMb"))
    print("PASS synthetic profiles: desktop, fanless portable, missing telemetry, multi-controller, duplicate location, reconnect")
}

@MainActor func validateAbout(_ about: AboutPanel) {
    let model = about.model
    precondition(model.credit == "由 bitsstdch 开发" && model.licenseID == "Apache-2.0")
    precondition(model.copyright.contains("bitsstdch") && !model.version.contains("—"))
    guard let text = model.license, text.contains("END OF TERMS AND CONDITIONS"),
          text.contains("Version 2.0, January 2004"),
          let file = Bundle.main.url(forResource: "NOTICE", withExtension: nil),
          let notice = try? String(contentsOf: file, encoding: .utf8),
          notice.contains("bitsstdch"), notice.contains(model.licenseID) else { fatalError("Bundled license") }
    let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("build/preview")
    try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    func select(_ title: String) {
        let item = NSApp.mainMenu!.items.first!.submenu!.item(withTitle: title)!
        precondition(NSApp.sendAction(item.action!, to: item.target, from: item))
    }
    func findText(_ view: NSView) -> NSTextView? {
        if let textView = view as? NSTextView, textView.string == text { return textView }
        return view.subviews.lazy.compactMap(findText).first
    }
    Task { @MainActor in
        select("关于 Mac 透视")
        let window = about.window!
        for (page, name, style) in [(AboutPage.overview, "about", NSAppearance.Name.aqua),
                                   (.license, "license", .aqua), (.license, "license-dark", .darkAqua),
                                   (.overview, "about-dark", .darkAqua)] {
            select(page == .overview ? "关于 Mac 透视" : "开源许可…")
            precondition(about.window === window && model.page == page)
            window.appearance = NSAppearance(named: style)
            try? await Task.sleep(nanoseconds: 250_000_000)
            let view = window.contentView!
            view.layoutSubtreeIfNeeded()
            if page == .license {
                let visible = findText(view)!
                precondition(!visible.isEditable && visible.isSelectable)
                precondition(visible.enclosingScrollView != nil)
            }
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try! bitmap.representation(using: .png, properties: [:])!
                .write(to: directory.appendingPathComponent(name + ".png"))
        }
        print("PASS", model.title, model.version, model.credit, model.licenseID, text.utf8.count, "bytes")
        NSApp.terminate(nil)
    }
}

private func verifyCPUContinuity() {
    let samples = (0..<6).map { i -> PowerSample in
        var s = PowerSample(date:Date(timeIntervalSince1970:Double(i*2)), source:"SMC")
        if i == 0 { return s }
        if i == 1 || i == 5 { s.cpu = 8; s.cpuSource = "IOReport" }
        else { s.cpuProcessEstimate = Double(i); s.cpuSource = "可读进程能量估算"; s.cpuProcessCount = 22 }
        return s
    }
    let native = PowerStats(samples,.cpu,seconds:60)
    let partial = PowerStats(samples,.cpuEstimate,seconds:60)
    precondition(native.duration == 4 && native.avg == 8 && native.current == 8)
    precondition(partial.duration == 6 && partial.avg == 3 && partial.current == nil)
    precondition(PowerStats(samples,.cpuEstimate,seconds:3).duration == 1)
    let export = try! exportData(.csv,data:[:],samples:samples,period:60)
    let text = String(decoding:export,as:UTF8.self)
    precondition(text.contains("CPU 可读进程估算") && text.contains("可读进程能量估算"))
    precondition(samples.dropFirst().allSatisfy { ($0.cpu == nil) != ($0.cpuProcessEstimate == nil) })
    var simultaneous = samples
    simultaneous[5].cpuProcessEstimate = 5
    precondition(PowerStats(simultaneous,.cpuEstimate,seconds:60).avg == 3.5)
    precondition(PowerStats(simultaneous,.cpu,seconds:60).avg == 8)
    print("PASS CPU time weighting, separated estimate and export")
}

func verifyCPUProfiles() {
    // Synthetic names and layouts are independent inputs, not a list of SKUs.
    for generation in 1...6 {
        let base = "Apple M\(generation)"
        for suffix in ["", " Pro", " Max", " Ultra", " Test Variant"] {
            let model = base + suffix
            precondition(ChipIdentity(brand: " \(model)\n", product: nil, report: base).model == model)
            precondition(ChipIdentity(brand: base, product: "T0000", report: model).model == model)
            precondition(ChipIdentity(brand: "arm64", product: model, report: nil).model == model)
        }
    }
    precondition(ChipIdentity(brand: "Apple M1", product: nil, report: "Apple M10 Max").model == "Apple M1")
    precondition(ChipIdentity(brand: "Apple M6", product: "Apple M6 Max", report: "Apple M6 Pro").model == "Apple M6")
    precondition(ChipIdentity(brand: "unknown", product: "Test Vendor 7", report: "N/A").model == "Test Vendor 7")
    precondition(ChipIdentity(brand: nil, product: " ", report: nil).model == "未报告")

    let pair = 0x1b588bb3, signed = Int(Int32(bitPattern: 0xda33d83d))
    precondition(CPUFamily.name(pair) == "Firestorm / Icestorm")
    precondition(CPUFamily.symbol(signed) == CPUFamily.symbol(0xda33d83d))
    precondition(CPUFamily.coreName(signed, compatible: "apple,avalanche · arm,v8") == "Avalanche")
    precondition(CPUFamily.coreName(pair, compatible: "arm,v8 · apple,icestorm") == "Icestorm")
    precondition(CPUFamily.coreName(pair, compatible: "apple,firestorm · apple,icestorm") == nil)
    precondition(CPUFamily.coreName(pair, compatible: "apple,firestorm-v2") == nil)
    precondition(CPUFamily.coreName(pair, compatible: "apple,everest") == nil)
    precondition(CPUFamily.coreName(0x6d0ccb0c, compatible: "apple,everest") == nil)
    precondition(CPUFamily.coreName(nil, compatible: "apple,sawtooth") == nil)
    precondition(CPUFamily.name(0xdeadbeef) == nil && CPUFamily.symbol(pair + (1 << 32)) == nil)

    typealias Props = [String: Any]
    typealias Level = (name: String, count: Int, l2: Int)
    let small = 4 << 20, large = 12 << 20
    func settings(_ levels: [Level]) -> Props {
        var values: Props = ["hw.nperflevels": levels.count, "hw.physicalcpu_max": levels.reduce(0) { $0 + $1.count }]
        for (i, level) in levels.enumerated() {
            let prefix = "hw.perflevel\(i)."
            values[prefix + "name"] = level.name
            values[prefix + "physicalcpu_max"] = level.count
            values[prefix + "l2cachesize"] = level.l2
        }
        return values
    }
    func group(_ start: Int, _ count: Int, _ cluster: Int, _ tag: String, _ cache: Int, die: Int = 0) -> [Props] {
        (0..<count).map { slot -> Props in
            ["die-id": die, "cluster-id": cluster, "cluster-type": tag, "cluster-core-id": slot,
             "cpu-id": cluster * 256 + slot, "logical-cpu-id": start + slot, "l2-cache-size": cache,
             "state": slot == 0 ? "running" : "waiting"]
        }
    }
    func profile(_ rows: [Props], _ values: Props, reported: Int? = nil) -> CPUProfile {
        let records = rows.map { row in CPUCore { row[$0] } }
        return CPUProfile(records, reported: reported) { values[$0] }
    }
    let native: Props = ["logical-cpu-id": Data([3,0,0,0]), "compatible": Data("apple,icestorm\0arm,v8\0".utf8)]
    let raw = profile([native], ["hw.cpufamily": Data([0xb3,0x8b,0x58,0x1b])])
    precondition(raw.family == pair && raw.cores.first?.logical == 3)
    precondition(CPUFamily.coreName(raw.family, compatible: raw.cores.first?.compatible) == "Icestorm")
    precondition(raw.coreNames == "1 × Icestorm" && raw.countSource == "设备树可用节点")
    let duplicate = profile([native,native],["hw.cpufamily":pair])
    precondition(!duplicate.uniqueCPUs && duplicate.coreNames == nil)
    let noDie = [0,1].map { index -> CPUCore in
        let row: Props = ["logical-cpu-id":index,"cluster-id":0]
        return CPUCore { row[$0] }
    }
    let unassignedRoots = CPUProfile(noDie,reported:nil,multipleRoots:true) { _ in nil }
    precondition(!unassignedRoots.uniqueCPUs && unassignedRoots.clusters.allSatisfy { $0.id == nil })
    precondition(profile([], ["hw.physicalcpu_max":Data([255,255,255,255])]).count == nil)
    precondition(profile([], ["hw.physicalcpu_max":true]).count == nil)
    precondition(coreInt("0x1c") == 28 && coreInt(3.5) == nil)

    // Counts, cache geometry and the order of performance classes may all vary.
    for p in [2, 4, 6, 8, 10] {
        for e in [2, 4, 6] {
            let values = settings([("Efficiency", e, small), ("Performance", p, large)])
            let rows = group(0, p, 7, "P", large) + group(p, e, 3, "E", small)
            let item = profile(Array(rows.reversed()), values, reported: 2)
            precondition(item.complete && item.count == p + e && item.disabled == 0)
            precondition(item.roles == ["E": "能效核心", "P": "性能核心"])
            precondition(item.breakdown == "\(e) 个能效核心 · \(p) 个性能核心")
        }
    }
    let mixed = group(0, 6, 0, "P", 16 << 20) + group(6, 6, 1, "M", 8 << 20) + group(12, 6, 2, "M", 8 << 20)
    let superLevels = settings([("Super", 6, 16 << 20), ("Performance", 12, 8 << 20)])
    precondition(profile(mixed, superLevels).roles == ["P": "超级核心", "M": "性能核心"])
    let custom = settings([("Efficiency", 2, small), ("Performance", 4, large), ("Experimental", 1, large)])
    let extra = group(0, 2, 0, "A", small) + group(2, 4, 1, "B", large) + group(6, 1, 2, "Z", large)
    precondition(profile(extra, custom).roles == ["A": "能效核心", "B": "性能核心", "Z": "Experimental"])

    // Die-local cluster and physical CPU IDs repeat. Logical CPU IDs do not.
    var dual = [Props]()
    for die in 0...1 {
        dual += group(die * 6, 4, 0, "P", large, die: die) + group(die * 6 + 4, 2, 1, "E", small, die: die)
    }
    var dualSettings = settings([("Performance", 8, large), ("Efficiency", 4, small)])
    dualSettings["hw.physicalcpu"] = 11
    dualSettings["hw.logicalcpu_max"] = 12
    dualSettings["hw.perflevel0.cpusperl2"] = 4
    let dualProfile = profile(dual, dualSettings, reported: 4)
    precondition(dualProfile.complete && dualProfile.count == 12 && dualProfile.available == 11 && dualProfile.threads == 12)
    precondition(dualProfile.clusters.compactMap(\.die) == [0, 0, 1, 1])
    precondition(dualProfile.clusters.compactMap(\.id) == [0, 1, 0, 1])
    precondition(dualProfile.roles["P"] == "性能核心")
    dualSettings["hw.perflevel0.cpusperl2"] = 3
    precondition(profile(dual, dualSettings).roles.isEmpty)
    var local = dual
    for i in local.indices {
        let id = local[i].removeValue(forKey: "cluster-id")
        local[i]["die-cluster-id"] = id
    }
    precondition(profile(local, dualSettings).clusters.count == 4)
    local[0]["die-id"] = nil
    precondition(!profile(local, dualSettings).complete)

    let rows = group(0, 2, 0, "P", large) + group(2, 2, 1, "E", small)
    let values = settings([("Performance", 2, large), ("Efficiency", 2, small)])
    var changed = rows
    changed[0]["logical-cluster-id"] = 1
    let fallback = profile(changed, values)
    precondition(fallback.complete && fallback.clusters.map(\.ids) == ["0 · 1", "2 · 3"])
    changed[0]["cluster-id"] = nil
    precondition(profile(changed, values).roles.isEmpty)
    for (key, bad) in [("logical-cpu-id", 1), ("l2-cache-size", small), ("cluster-id", 1)] {
        changed = rows
        changed[0][key] = bad
        precondition(profile(changed, values).roles.isEmpty)
    }
    changed = rows
    changed[0]["cluster-type"] = "E"
    precondition(profile(changed, values).roles.isEmpty)
    changed = rows
    changed[0]["l2-cache-size"] = nil
    precondition(profile(changed, values).roles.isEmpty)
    changed = rows
    changed[0]["logical-cpu-id"] = UInt32.max
    precondition(!profile(changed, values).complete)
    changed = rows
    for i in changed.indices { changed[i]["logical-cpu-id"] = nil }
    precondition(profile(changed, values).complete)
    changed[0]["cpu-id"] = 1
    precondition(profile(changed, values).roles.isEmpty)
    changed = rows
    changed[0]["die-id"] = nil
    precondition(!profile(changed, values).complete)
    precondition(profile(rows, values, reported: 3).roles.isEmpty)
    let unassigned = profile(rows + [["state": "disabled"], ["status": "fail-test"]], values)
    precondition(unassigned.complete && unassigned.disabled == 2 && unassigned.cores.count == 4)

    let tied = group(0, 2, 0, "P", small) + group(2, 2, 1, "E", small)
    precondition(profile(tied, values).roles.isEmpty) // Both would claim the same class.
    let tiedSettings = settings([("Efficiency", 2, small), ("Performance", 2, small)])
    precondition(profile(tied, tiedSettings).roles.isEmpty)
    var partial = values
    partial["hw.perflevel0.name"] = nil
    precondition(profile(rows, partial).roles.isEmpty)
    partial = values
    partial["hw.physicalcpu_max"] = 6
    let contradictory = profile(rows, partial)
    precondition(contradictory.count == 6 && contradictory.roles.isEmpty && contradictory.breakdown == nil)
    let missingLevel: Props = ["hw.nperflevels": 2, "hw.perflevel0.physicalcpu_max": 2,
                               "hw.perflevel0.name": "Performance", "hw.perflevel0.l2cachesize": large]
    let incomplete = profile(rows, missingLevel)
    precondition(incomplete.count == 4 && incomplete.roles.isEmpty && incomplete.breakdown == nil)
    precondition(profile([], missingLevel).count == nil)
    let configured = profile([], ["hw.physicalcpu": 3, "machdep.cpu.core_count": 4, "hw.ncpu": 8])
    precondition(configured.count == 4 && configured.available == 3 && configured.threads == 8)
    precondition(profile([], values).count == 4 && profile(rows, [:]).count == 4)
    let absent = profile([], [:])
    precondition(absent.count == nil && absent.breakdown == nil && absent.roles.isEmpty)
    print("PASS synthetic M1–M6 names, CPU families, variable core layouts, dual dies and ambiguous groups")
}
