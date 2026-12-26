// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

struct Browser: View {
    let area: Area
    @EnvironmentObject private var store: Inventory
    var body: some View {
        if let selected = store.selected(in:area) {
            HSplitView {
                tree(selected).frame(minWidth:294,idealWidth:386,maxWidth:600)
                Details(item:selected).id(selected.id).frame(minWidth:418,maxWidth:.infinity)
            }.padding(.leading,18).padding(.trailing,2).padding(.bottom,15)
        } else { LoadingView(area:area) }
    }
    func tree(_ chosen: Device) -> some View {
        let all = store.all(area)
        let expanded = store.expanded[area] ?? []
        let open = all.filter { $0.hasChildren }.map(\.id)
        let complete = expanded.isSuperset(of: open)
        let rows = all.filter { expanded.isSuperset(of:$0.parents) }
        return VStack(spacing:0) {
            HStack(spacing:6) {
                Text((area == .thunderbolt || area == .usb) ? "连接拓扑" : "设备列表").font(.system(size:13,weight:.semibold))
                Text("\(all.count)").finePrint()
                Spacer()
                if let date = store.data[area]?.date {
                    Text(timeLabel(date)).font(.system(size:11)).stableDigits().foregroundColor(muted).help("上次采集时间")
                }
                if !open.isEmpty {
                    ActionButton(complete ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",complete ? "全部折叠" : "全部展开") {
                        if complete {
                            store.expanded[area] = []
                            if let root = chosen.parents.first { store.selection[area] = root }
                        } else { store.expanded[area] = Set(open) }
                    }
                }
                if store.loading.contains(area) {
                    ProgressView().controlSize(.mini).frame(width:30)
                } else {
                    ActionButton("arrow.clockwise","仅刷新本页") { store.reload([area]) }
                }
            }.padding(.leading,15).padding(.trailing,7).frame(height:46)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:2) {
                        ForEach(rows) { row in
                            OutlineRow(item:row, isOpen:expanded.contains(row.id),isActive:row.id == chosen.id).id(row.id)
                        }
                    }.padding(7)
                }
                .onAppear {
                    if let n = rows.firstIndex(where: { $0.id == chosen.id }), n > 6 {
                        DispatchQueue.main.async { proxy.scrollTo(chosen.id,anchor:.center) }
                    }
                }
            }
        }.surface(tile,in:RoundedRectangle(cornerRadius:14))
        .overlay(RoundedRectangle(cornerRadius:14).stroke(strokeColor)).padding(.trailing,8)
    }
}
struct OutlineRow: View {
    @EnvironmentObject private var store: Inventory
    let item: Device
    let isOpen: Bool
    let isActive: Bool
    @LocalState private var hover = false
    var area: Area { item.area }
    var body: some View {
        HStack(spacing:0) {
            if item.depth > 0 {
                HStack(spacing:0) {
                    ForEach(0..<item.depth,id:\.self) { _ in
                        Rectangle().fill(Color.secondary.opacity(0.20)).frame(width:1).frame(width:13)
                    }
                }.padding(.leading,4)
            }
            if item.hasChildren {
                Button {
                    if isOpen {
                        store.expanded[area]?.remove(item.id)
                        if store.selected(in:area)?.parents.contains(item.id) == true { store.selection[area] = item.id }
                    } else { store.expanded[area,default:[]].insert(item.id) }
                } label: {
                    Image(systemName:isOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size:10,weight:.semibold)).foregroundColor(muted).frame(width:20,height:29)
                }.buttonStyle(HitStyle(radius:5)).help(isOpen ? "折叠分支" : "展开分支")
            } else { Color.clear.frame(width:20,height:18) }
            Button { store.selection[area] = item.id } label: {
                HStack(spacing:8) {
                    Image(systemName: NSImage(systemSymbolName:item.node.icon,accessibilityDescription:nil) == nil ? area.icon : item.node.icon)
                        .font(.system(size:15,weight:.medium)).foregroundColor(isActive || item.depth == 0 ? area.ink : muted).frame(width:20)
                    VStack(alignment:.leading,spacing:3) {
                        Text(item.node.title).font(.system(size:13,weight: isActive || item.depth == 0 ? .semibold : .regular)).lineLimit(1)
                        if !item.node.subtitle.isEmpty {
                            Text(item.node.subtitle).font(.system(size:11)).foregroundColor(muted).lineLimit(1)
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                    if !item.node.badge.isEmpty {
                        Tag(item.node.badge, area.ink).frame(maxWidth:area == .thunderbolt ? 152 : 105,alignment:.trailing).fixedSize(horizontal:true,vertical:false)
                    }
                }.padding(.trailing,8).frame(height:48).contentShape(Rectangle())
            }.buttonStyle(PlainButtonStyle())
        }
        .surface((isActive ? area.ink.opacity(0.12) : (hover ? Color.primary.opacity(0.045) : .clear)),in:RoundedRectangle(cornerRadius:9))
        .onHover { hover = $0 }
        .help(([item.node.title,item.node.subtitle,item.node.badge].filter { !$0.isEmpty }).joined(separator:" · "))
        .contextMenu {
            Button("复制设备信息") { store.copy(item.report(store.visible)) }
            Button("在全部硬件中搜索设备名") { store.query = item.node.title }
        }
    }
}

struct Details: View {
    @EnvironmentObject private var store: Inventory
    let item: Device
    @LocalState private var find = ""
    @LocalState private var filtering = false
    @LocalState private var active = false
    var body: some View {
        let node = item.node
        let groups: [HWGroup] = node.groups.compactMap { g in
            let fields = g.fields.filter { f in
                find.isEmpty || g.title.localizedCaseInsensitiveContains(find) ||
                f.name.localizedCaseInsensitiveContains(find) || f.shown(store.visible).localizedCaseInsensitiveContains(find)
            }
            return fields.isEmpty ? nil : HWGroup(g.title,fields)
        }
        VStack(alignment:.leading,spacing:0) {
            HStack(alignment:.center,spacing:9) {
                Glyph(node.icon,item.area.ink,40)
                VStack(alignment:.leading,spacing:5) {
                    Text(node.title).font(.system(size:18,weight:.semibold)).selectableText().fixedSize(horizontal:false,vertical:true)
                    HStack(spacing:7) {
                        Tag(node.badge,item.area.ink)
                        if !node.subtitle.isEmpty { Text(node.subtitle).finePrint().lineLimit(2).help(node.subtitle).selectableText() }
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
                ActionButton("line.3.horizontal.decrease","筛选本设备字段",active:filtering) {
                    filtering.toggle()
                    if !filtering { find = "" } else { active = true }
                }
                ActionButton("doc.on.doc","复制本设备的可见信息") { store.copy(item.report(store.visible)) }
            }.padding(.bottom,12)
            if !item.path.isEmpty {
                Button {
                    if let key = item.parent { store.selection[item.area] = key }
                } label: {
                    HStack(spacing:6) {
                        Image(systemName:"arrow.turn.left.up")
                        Text(item.path.joined(separator:"  ›  ")).lineLimit(2).truncationMode(.middle)
                    }.font(.system(size:12)).foregroundColor(blueInk)
                }.buttonStyle(PlainButtonStyle()).help("返回上一级").padding(.bottom,12)
            }
            if !filtering { RelatedBar(item:item) }
            if filtering {
                HStack {
                    TextField("筛选此设备的字段或值",text:$find).textFieldStyle(RoundedBorderTextFieldStyle()).focusField($active)
                        .onExitCommand { find = ""; filtering = false }
                    Button("完成") { find = ""; filtering = false }.buttonStyle(PlainButtonStyle()).foregroundColor(blueInk)
                }.padding(.bottom,10)
            }
            ScrollView {
                LazyVStack(alignment:.leading, spacing:13) {
                    if !find.isEmpty && groups.isEmpty {
                        Text("没有匹配的字段").finePrint().padding()
                    }
                    ForEach(groups.indices,id:\.self) { i in
                        GroupCard(group:groups[i])
                    }
                    if !node.children.isEmpty && find.isEmpty {
                        VStack(alignment:.leading,spacing:8) {
                            Text("下级节点").cardTitle()
                            ForEach(node.children.indices,id:\.self) { i in
                                Button {
                                    store.expanded[item.area,default:[]].insert(item.id)
                                    store.selection[item.area] = item.id + "/\(i)"
                                } label: {
                                    HStack {
                                        Text(node.children[i].title).lineLimit(1)
                                        Spacer()
                                        Tag(node.children[i].badge,item.area.ink)
                                        Image(systemName:"chevron.right").foregroundColor(muted).font(.caption)
                                    }.padding(6)
                                }.buttonStyle(HitStyle())
                            }
                        }.card(15)
                    }
                }.padding(1)
            }
        }.padding(.leading,12).padding(.trailing,20).padding(.top,5)
    }
}
struct GroupCard: View {
    let group: HWGroup
    @EnvironmentObject private var store: Inventory
    @LocalState private var closed = false
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            Button { closed.toggle() } label: {
                HStack(spacing:8) {
                    Text(group.title).font(.system(size:14,weight:.semibold)).multilineTextAlignment(.leading)
                    Spacer()
                    Image(systemName:closed ? "chevron.right" : "chevron.down").font(.system(size:10,weight:.semibold)).foregroundColor(muted)
                }.padding(.vertical,13).contentShape(Rectangle())
            }.buttonStyle(PlainButtonStyle())
            if !closed {
                ForEach(group.fields.indices,id:\.self) { i in
                    Divider().opacity(0.65)
                    FieldLine(field:group.fields[i])
                }
            }
        }.padding(.horizontal,15).card(0)
    }
}
struct FieldLine: View {
    @EnvironmentObject private var store: Inventory
    let field: HWField
    @LocalState private var hover = false
    var body: some View {
        let hidden = field.isPrivate && !store.visible
        let text = field.shown(store.visible)
        HStack(alignment:.top,spacing:12) {
            Text(field.name).font(.system(size:12)).foregroundColor(muted)
                .fixedSize(horizontal:false,vertical:true).frame(width:130,alignment:.leading).selectableText()
            Text(text).font(.system(size:13)).lineSpacing(2).selectableText()
                .fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading)
            if hidden {
                Button { store.visible = true } label: { Image(systemName:"eye.slash").frame(width:18).foregroundColor(muted) }
                    .buttonStyle(PlainButtonStyle()).help("显示全部敏感字段")
            } else {
                Button { store.copy(text) } label: { Image(systemName:"doc.on.doc").font(.system(size:12)).frame(width:18).foregroundColor(blueInk) }
                    .buttonStyle(PlainButtonStyle()).help("复制字段值").opacity(hover ? 1 : 0)
            }
        }.padding(.vertical,9).contentShape(Rectangle()).onHover { hover = $0 }
        .contextMenu {
            Button("复制字段值") { store.copy(text) }.disabled(hidden)
            Button("在全部硬件中搜索此值") { store.query = text }.disabled(hidden || field.isPrivate)
        }
    }
}

struct SearchPane: View {
    @EnvironmentObject private var store: Inventory
    var query: String
    var body: some View {
        let matches = store.search(query)
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text("共 \(matches.count) 个匹配节点").finePrint()
                Spacer()
                Button("退出搜索") { store.query = "" }.buttonStyle(PlainButtonStyle()).foregroundColor(blueInk)
            }
            if matches.isEmpty {
                VStack(spacing:10) {
                    Glyph("magnifyingglass",muted,42)
                    Text("未找到匹配的硬件信息").cardTitle()
                    Text("可用设备名称、VID/PID、驱动包名或字段名搜索。敏感字段的值不参与全局搜索。").finePrint()
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing:7) {
                        ForEach(matches) { row in
                            Button {
                                store.go(row.area,row)
                            } label: {
                                HStack(spacing:12) {
                                    Glyph(row.node.icon,row.area.ink,34)
                                    VStack(alignment:.leading,spacing:5) {
                                        HStack { Text(row.node.title).font(.system(size:14,weight:.semibold)).lineLimit(1); Tag(row.node.badge,row.area.ink) }
                                        Text(context(row)).finePrint().lineLimit(1).truncationMode(.middle)
                                    }
                                    Spacer()
                                    Text(row.area.label).foregroundColor(row.area.ink).font(.system(size:12))
                                    Image(systemName:"chevron.right").foregroundColor(muted)
                                }.padding(.horizontal,16).frame(height:68)
                            }.buttonStyle(HitStyle(radius:12)).surface(tile,in:RoundedRectangle(cornerRadius:12))
                        }
                    }
                }.id(query)
            }
        }.padding(.horizontal,24).padding(.bottom,16)
    }
    func context(_ row: Device) -> String {
        let words = query.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        for g in row.node.groups {
            for f in g.fields where !f.isPrivate {
                let line = f.name + "   " + f.value
                if words.contains(where:line.lowercased().contains) { return line }
            }
        }
        return (row.path + [row.node.subtitle]).filter { !$0.isEmpty }.joined(separator:"  ›  ")
    }
}
