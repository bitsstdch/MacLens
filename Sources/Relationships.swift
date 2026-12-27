// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SwiftUI

struct Relationship: Identifiable {
    var target: Device
    var label: String
    var id: String { target.id }
}

private extension Device {
    var location: String? {
        let id = area == .network ? field("USB 位置 ID") : field("位置 ID")
        guard let id, let number = UInt32(id.lowercased().replacingOccurrences(of:"0x",with:""),radix:16), number != 0 else { return nil }
        return String(number)
    }
    var sockets: Set<String> {
        Set(node.groups.flatMap(\.fields).filter { $0.name == "物理接口标识" && !$0.value.isEmpty }.map(\.value))
    }
    var bundles: Set<String> {
        var result = Set<String>()
        for g in node.groups where g.title != "本机驱动包版本" {
            for f in g.fields where !f.isPrivate {
                guard let id = f.value.split(whereSeparator: { $0.isWhitespace }).first, id.contains(".") else { continue }
                result.insert(String(id))
            }
        }
        return result
    }
}

extension Inventory {
    // Cross-links intentionally target the physical socket, not a presumed path through a dock.
    // USB2 side-band functions and USB4 tunnels can share a socket.
    func links(for item: Device) -> [Relationship] {
        var result = [Relationship]()
        func add(_ d: Device?,_ label: String) {
            guard let d, d.id != item.id, !result.contains(where: { $0.target.id == d.id }) else { return }
            result.append(Relationship(target:d,label:label))
        }
        func root(_ item: Device) -> Device? {
            guard let key = item.parents.first else { return item }
            return all(item.area).first { $0.id == key }
        }
        let usb = all(.usb)
        let tb = all(.thunderbolt)
        let others = all(.peripherals)
        if item.area == .storage || item.area == .thunderbolt {
            let disks = all(.storage).filter { $0.depth == 0 && $0.field("物理磁盘") != nil }
            let endpoints = tb.filter { $0.field("块设备注册表 ID") != nil }
            for endpoint in endpoints {
                guard let id = endpoint.field("块设备注册表 ID"), let bsd = endpoint.field("物理磁盘"),
                      endpoints.filter({ $0.field("块设备注册表 ID") == id && $0.field("物理磁盘") == bsd }).count == 1 else { continue }
                let matching = disks.filter { $0.field("注册表 ID") == id && $0.field("物理磁盘") == bsd }
                guard matching.count == 1, let disk = matching.first else { continue }
                if item.id == disk.id { add(endpoint,"查看雷电路径") }
                if item.id == endpoint.id || (endpoint.parents.contains(item.id) && item.field("物理磁盘 " + bsd) != nil) {
                    add(disk,"磁盘详情 · " + bsd)
                }
            }
        }
        if item.area == .thunderbolt {
            if item.node.icon == "display", let path = item.field("传输路径") {
                let screens = others.filter { $0.node.icon == "display" && $0.field("系统路径") == path }
                if screens.count == 1 { add(screens.first,"显示模式与时序") }
            }
            let sockets = root(item)?.sockets ?? []
            for socket in sockets.sorted() where item.depth == 0 || sockets.count == 1 {
                guard tb.filter({$0.depth == 0 && $0.sockets.contains(socket)}).count == 1 else { continue }
                for controller in usb where controller.depth == 0 && controller.sockets.contains(socket) {
                    let count = usb.filter { $0.parents.first == controller.id }.count
                    let branches = usb.filter { $0.parent == controller.id && $0.node.title == item.node.title }
                    if branches.count == 1 && item.node.subtitle.hasPrefix("USB") && item.field("厂商 ID") == branches[0].field("供应商 ID · VID") && item.field("产品 ID") == branches[0].field("产品 ID · PID") && item.field("厂商 ID") != nil {
                        add(branches.first,"查看 USB 分支")
                    }
                    add(controller,(sockets.count > 1 ? socket : "同口") + " USB 拓扑 · \(count) 个节点")
                }
            }
        }
        if item.area == .peripherals, item.node.icon == "display", let path = item.field("系统路径") {
            let matches = tb.filter { $0.node.icon == "display" && $0.field("传输路径") == path }
            if matches.count == 1 { add(matches.first,"查看显示链路") }
        }
        if item.area == .usb {
            if item.depth > 0, let location = item.location, usb.filter({$0.depth > 0 && $0.location == location}).count == 1 {
                for entry in all(.network) where entry.location == location { add(entry,"网络协商速率") }
                for entry in all(.storage) where entry.location == location && entry.field("USB 连接速率") != nil { add(entry,entry.node.title) }
                for entry in others where entry.location == location && entry.field("传输") == "USB" { add(entry,"HID 接口") }
            }
            if let socket = item.field("主机接口") ?? root(item)?.field("物理接口标识") {
                let peers = tb.filter { $0.depth == 0 && $0.sockets.contains(socket) }
                if peers.count == 1, let host = peers.first {
                    add(host,host.node.icon == "cable.connector" ? "USB-C 接口详情" : "雷电 / USB4 接口详情")
                }
            }
        } else if (item.area == .network || (item.area == .storage && item.field("USB 名称") != nil) || (item.area == .peripherals && item.field("传输") == "USB")), let location = item.location {
            let matches = usb.filter { $0.depth > 0 && $0.location == location }
            if matches.count == 1 { add(matches.first,"查看 USB 链路") }
        }
        if item.area != .drivers {
            let ids = item.bundles
            if !ids.isEmpty {
                for driver in all(.drivers) where !driver.parents.isEmpty && ids.contains(driver.node.subtitle) {
                    add(driver,"驱动 · " + driver.node.title)
                }
            }
        } else if item.depth > 0 && item.node.subtitle.contains(".") {
            for a in Area.hardware where a != .drivers {
                for device in all(a) where device.bundles.contains(item.node.subtitle) { add(device,a.label + " · " + device.node.title) }
            }
        }
        return result
    }
}

struct RelatedBar: View {
    @EnvironmentObject var store: Inventory
    let item: Device
    var body: some View {
        let links = store.links(for:item)
        if let top = links.first {
            HStack(spacing:4) {
                Button { store.go(top.target.area,top.target) } label: {
                    HStack(spacing:7) {
                        Image(systemName:"link")
                        Text(top.label).lineLimit(1)
                        if !top.target.node.badge.isEmpty && !top.label.hasPrefix("同口 USB 拓扑") {
                            Text(top.target.node.badge).fontWeight(.semibold).lineLimit(1)
                        }
                        Image(systemName:"arrow.up.right").font(.system(size:10,weight:.semibold))
                    }.font(.system(size:12)).foregroundColor(blueInk).padding(.vertical,7).padding(.horizontal,8)
                }.buttonStyle(HitStyle(on:true,radius:7)).help(top.target.node.title)
                Spacer(minLength:0)
                if links.count > 1 {
                    Menu {
                        ForEach(links) { link in
                            Button {
                                store.go(link.target.area,link.target)
                            } label: {
                                Label([link.label,link.target.node.badge].filter { !$0.isEmpty }.joined(separator:"   "),systemImage:link.target.area.icon)
                            }
                        }
                    } label: {
                        Text("全部关联（\(links.count)）")
                    }.menuStyle(BorderlessButtonMenuStyle()).fixedSize().font(.system(size:12))
                }
            }.padding(.bottom,11)
        }
    }
}
