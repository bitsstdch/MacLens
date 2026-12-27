// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

struct Overview: View {
    @EnvironmentObject private var store: Inventory
    let monitor: Monitor
    var mac: Device? { store.all(.core).first }
    func named(_ s: String) -> Device? {
        let title = ["CPU":"中央处理器 CPU","GPU":"图形处理器 GPU","ANE":"神经网络引擎 ANE"][s] ?? s
        return store.all(.core).first { $0.depth == 0 && $0.node.title == title }
    }
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:16) {
                hero
                HStack(alignment:.top,spacing:16) {
                    SummaryPower(monitor:monitor).frame(maxWidth:.infinity)
                    links.frame(maxWidth:.infinity)
                }
                HStack {
                    Text("硬件速查").cardTitle()
                    Spacer()
                    Text(store.loading.isEmpty ? "本机只读采集" : "正在更新硬件信息…").finePrint()
                }.padding(.top,4)
                HStack(spacing:12) {
                    let disk = store.all(.storage).first { $0.depth == 0 && $0.node.icon == "internaldrive" } ?? store.all(.storage).first { $0.depth == 0 && $0.field("容量") != nil }
                    let ram = named("内存")
                    let usb = store.all(.usb)
                    let drivers = store.all(.drivers).filter { $0.depth > 0 }
                    shortcut(.core,"内存",ram?.node.badge ?? "—",ram?.node.subtitle ?? "内存规格",ram,"memorychip")
                    shortcut(.storage,"存储",disk?.node.badge ?? "—",disk?.node.title ?? "磁盘与总线",disk)
                    shortcut(.usb,"USB 设备",usb.isEmpty ? "—" : "\(usb.filter { $0.depth > 0 }.count) 个节点","\(usb.filter { $0.depth == 0 }.count) 条主总线",usb.first)
                    shortcut(.drivers,"驱动与模块",drivers.isEmpty ? "—" : "\(drivers.count) 项","查看版本与绑定设备",store.all(.drivers).first)
                }
                MachineBand(monitor:monitor)
            }.padding(.horizontal,24).padding(.bottom,22)
        }
    }
    var hero: some View {
        Button { store.go(.core,mac) } label: {
            HStack(spacing:18) {
                Image(systemName:mac?.node.icon ?? "laptopcomputer")
                    .font(.system(size:44,weight:.light)).foregroundColor(Color(red:0.75,green:0.91,blue:1))
                    .frame(width:65)
                VStack(alignment:.leading,spacing:6) {
                    Text(mac?.node.title ?? "正在读取 Mac…").font(.system(size:24,weight:.semibold,design:.rounded))
                    Text(mac?.field("系统版本") ?? "macOS").opacity(0.77).font(.system(size:12)).lineLimit(1)
                    if let model = mac?.node.badge {
                        Text(model).opacity(0.7).font(.system(size:11,design:.monospaced))
                    }
                }
                Spacer()
                VStack(alignment:.trailing,spacing:8) {
                    HStack(spacing:7) {
                        Image(systemName:"apple.logo").font(.system(size:18))
                        Text(mac?.field("芯片") ?? "—").font(.system(size:20,weight:.semibold,design:.rounded))
                    }
                    if let detail = named("CPU")?.field("核心配置") {
                        Text(detail).font(.system(size:12)).opacity(0.86).lineLimit(1).minimumScaleFactor(0.8)
                    }
                    HStack(spacing:12) {
                        ForEach(["CPU","GPU","ANE"],id:\.self) { name in
                            if let text = named(name)?.node.badge, !text.isEmpty {
                                HStack(spacing:4) {
                                    Text(name).opacity(0.7)
                                    Text(text).fontWeight(.medium)
                                }.font(.system(size:12))
                            }
                        }
                    }
                }
                Image(systemName:"chevron.right").font(.system(size:12,weight:.semibold)).opacity(0.75)
            }.foregroundColor(.white).padding(.horizontal,24).frame(height:124)
            .background(
                ZStack {
                    LinearGradient(gradient:Gradient(colors:[Color(red:0.075,green:0.145,blue:0.26),Color(red:0.105,green:0.255,blue:0.43),Color(red:0.12,green:0.235,blue:0.405)]),startPoint:.topLeading,endPoint:.bottomTrailing)
                    if #available(macOS 12, *) { Canvas { c,size in
                        for i in 0..<10 {
                            let j = CGFloat(i)
                            let x = size.width*0.50+j*10
                            var p = Path()
                            p.move(to:CGPoint(x:x-130,y:-5))
                            p.addLine(to:CGPoint(x:x-130,y:14+j*2))
                            p.addLine(to:CGPoint(x:x-92,y:52+j*2))
                            p.addLine(to:CGPoint(x:x+4,y:52+j*2))
                            p.addLine(to:CGPoint(x:x+71,y:119+j*2))
                            p.addLine(to:CGPoint(x:x+71,y:150))
                            let ink = Color(red:0.37,green:0.83,blue:1).opacity(i == 4 ? 0.42 : 0.115)
                            c.stroke(p,with:.color(ink),lineWidth:1)
                            if i % 3 == 1 {
                                c.fill(Path(ellipseIn:CGRect(x:x+1,y:49+j*2,width:6,height:6)),with:.color(ink))
                            }
                        }
                    } }
                }
            ).clipShape(RoundedRectangle(cornerRadius:17))
        }.buttonStyle(PlainButtonStyle()).help("查看整机与芯片")
    }
    var links: some View {
        let tb = store.all(.thunderbolt)
        let dock = tb.first { $0.node.icon == "externaldrive.connected.to.line.below" }
        let usbRoots = store.all(.usb).filter { $0.depth == 1 }
        let usb = usbRoots.max { left, right in
            func rate(_ device: Device) -> Double {
                let value = device.field("UsbLinkSpeed")?.split(separator:" ").first ?? ""
                return Double(value) ?? 0
            }
            return rate(left) < rate(right)
        } ?? store.all(.usb).first
        let network = store.all(.network).first { $0.field("当前协商速率") != nil } ?? store.all(.network).first
        let screens = store.all(.peripherals).filter { $0.depth == 0 && ["display","laptopcomputer"].contains($0.node.icon) }
        let display = screens.first { $0.field("主显示器") == "是" } ?? screens.first { $0.field("在线") == "是" } ?? screens.first
        return VStack(spacing:0) {
            HStack {
                Text("连接速览").cardTitle()
                Spacer()
                Text("链路 / 模式").finePrint()
            }.frame(height:23).padding(.bottom,9)
            link(.thunderbolt,"雷电 / USB4",dock ?? tb.first)
            Divider()
            link(.usb,"USB",usb)
            Divider()
            link(.network,"网络",network)
            Divider()
            link(.peripherals,"显示器",display)
        }.frame(height:260).card()
    }
    func link(_ area: Area,_ name: String,_ item: Device?) -> some View {
        Button { store.go(area,item) } label: {
            HStack(spacing:10) {
                Glyph(area.icon,area.ink,30)
                VStack(alignment:.leading,spacing:3) {
                    Text(name + (area == .usb && item?.node.subtitle.contains("USB4 隧道") == true ? " · USB4 隧道" : ""))
                        .font(.system(size:11)).foregroundColor(muted)
                    Text(item?.node.title ?? (store.loading.contains(area) ? "正在读取…" : "未报告"))
                        .lineLimit(1).font(.system(size:13,weight:.medium))
                }.frame(maxWidth:.infinity,alignment:.leading)
                Tag(item?.node.badge ?? "",area.ink)
                Image(systemName:"chevron.right").font(.system(size:10,weight:.medium)).foregroundColor(muted)
            }.frame(maxHeight:.infinity).padding(.horizontal,3)
        }.buttonStyle(HitStyle()).help(item?.node.title ?? name)
    }
    func shortcut(_ area: Area,_ title: String,_ main: String,_ line: String,_ node: Device?,_ icon: String? = nil) -> some View {
        Button { store.go(area,node) } label: {
            VStack(alignment:.leading,spacing:8) {
                HStack {
                    Image(systemName:icon ?? area.icon).foregroundColor(area.ink).font(.system(size:15))
                    Text(title).font(.system(size:12,weight:.medium)).foregroundColor(muted)
                    Spacer()
                    Image(systemName:"chevron.right").foregroundColor(muted).font(.system(size:10))
                }
                Text(main).font(.system(size:21,weight:.semibold,design:.rounded)).lineLimit(1).minimumScaleFactor(0.7)
                Text(line).finePrint().lineLimit(1)
            }.frame(maxWidth:.infinity,alignment:.leading).padding(15)
        }.buttonStyle(HitStyle(radius:15)).card(0)
    }
}

private struct SummaryPower: View {
    @ObservedObject var monitor: Monitor
    @EnvironmentObject private var store: Inventory
    var body: some View {
        let stats = monitor.stats(.system,60)
        return VStack(alignment:.leading,spacing:10) {
            HStack {
                Text("整机功耗").cardTitle()
                if monitor.paused { Tag("暂停",accentOrange) }
                Spacer()
                Button("实时详情  ›") { monitor.meter = .system; store.go(.live) }.buttonStyle(PlainButtonStyle()).foregroundColor(blueInk)
            }.frame(height:23)
            HStack(alignment:.lastTextBaseline,spacing:5) {
                Text(formatted(stats.current)).font(.system(size:29,weight:.semibold,design:.rounded)).stableDigits()
                Text("W").font(.system(size:15,weight:.medium)).foregroundColor(muted)
                Spacer()
                Text("近 1 分钟均值").finePrint()
                Text(formatted(stats.avg,1,"W")).font(.system(size:15,weight:.medium,design:.rounded)).stableDigits().foregroundColor(mintInk)
            }
            PowerPlot(samples:monitor.series,meter:.system,seconds:60,ink:mintInk,compact:true)
            Spacer(minLength:0)
            HStack {
                Text(monitor.last.source.isEmpty ? "等待采样" : monitor.last.source).finePrint().lineLimit(1)
                Spacer()
                Text("峰值  " + formatted(stats.peak,1,"W")).finePrint().stableDigits()
            }
        }.frame(height:260).card()
    }
}
private struct MachineBand: View {
    @ObservedObject var monitor: Monitor
    @EnvironmentObject private var store: Inventory
    var body: some View {
        Button { store.go(.live) } label: {
            HStack(spacing:12) {
                part("cpu","CPU",formatted(monitor.usage.busy,1,"%"))
                Divider()
                if let temperature = monitor.last.cpuTemperature {
                    part("thermometer.medium",monitor.last.temperatureKey ?? "温度",formatted(temperature,1,"°C"))
                } else {
                    part("thermometer","热状态",monitor.usage.thermal)
                }
                Divider()
                if monitor.last.fans.isEmpty {
                    part("memorychip","固定内存",formatted(monitor.usage.wiredGiB,1,"GiB"))
                } else {
                    part("fan","风扇",monitor.last.fans.map { formatted($0,0) }.joined(separator:" / ") + " RPM")
                }
                Divider()
                if monitor.capabilities.hasBattery {
                    part(monitor.last.external == true ? "battery.100percent.bolt" : "battery.75percent","电池",formatted(monitor.last.percent,0,"%"))
                } else {
                    part("memorychip","活跃内存",formatted(monitor.usage.activeGiB,1,"GiB"))
                }
            }.frame(height:20).padding(.vertical,14).padding(.horizontal,5)
        }.buttonStyle(HitStyle(radius:15)).card(0)
    }
    func part(_ icon: String,_ name: String,_ value: String) -> some View {
        HStack(spacing:6) {
            Image(systemName:icon).foregroundColor(muted)
            Text(name).finePrint()
            Text(value).font(.system(size:13,weight:.medium)).lineLimit(1).stableDigits().minimumScaleFactor(0.85)
        }.frame(maxWidth:.infinity)
    }
}
