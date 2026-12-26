// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

struct MainView: View {
    @EnvironmentObject var store: Inventory
    let meter: Monitor
    @LocalState private var searching = false
    var searchActive: Bool { !store.query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }
    var body: some View {
        HStack(spacing:0) {
            VStack(alignment:.leading,spacing:0) {
                HStack(spacing:6) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width:36,height:36)
                    Text("Mac 透视").font(.system(size:18,weight:.semibold)).lineLimit(1)
                    Spacer(minLength:0)
                    Button { (NSApp.delegate as? MacLens)?.info(nil) } label: {
                        Image(systemName:"info.circle").font(.system(size:15)).foregroundColor(muted)
                            .frame(width:24,height:26)
                    }.buttonStyle(HitStyle(radius:6)).help("关于 Mac 透视与开源许可")
                        .accessibility(label:Text("关于 Mac 透视与开源许可"))
                }.padding(.horizontal,14).padding(.top,38).padding(.bottom,15)
                ScrollView(showsIndicators:false) {
                    VStack(alignment:.leading,spacing:3) {
                        navigation(nil,[.overview, .live])
                        navigation("连接",[.thunderbolt,.usb,.network])
                        navigation("硬件",[.core,.peripherals,.storage,.power,.drivers])
                    }.padding(.horizontal,11)
                }
                Divider().padding(.horizontal,17)
                SideStatus(monitor: meter)
            }.frame(width:186).background(rail)
            Divider()
            VStack(spacing:0) {
                HStack(spacing:7) {
                    Text(searchActive ? "搜索结果" : store.tab.label).font(.system(size:21,weight:.semibold))
                    Spacer()
                    HStack(spacing:7) {
                        Image(systemName:"magnifyingglass").foregroundColor(muted)
                        TextField("搜索设备、芯片、驱动或参数",text:$store.query)
                            .textFieldStyle(PlainTextFieldStyle()).focusField($searching, global:true).font(.system(size:13))
                            .onExitCommand { store.query = ""; searching = false }
                        if !store.query.isEmpty {
                            Button { store.query = ""; searching = false } label: { Image(systemName:"xmark.circle.fill").foregroundColor(muted) }
                                .buttonStyle(PlainButtonStyle())
                        } else {
                            Text("⌘F").font(.system(size:11)).foregroundColor(muted)
                        }
                    }.padding(.horizontal,10).frame(width:255,height:33).surface(tile,in:RoundedRectangle(cornerRadius:10))
                        .overlay(RoundedRectangle(cornerRadius:10).stroke(searching ? blueInk.opacity(0.7) : strokeColor,lineWidth:1))
                    Divider().frame(height:20).padding(.horizontal,6)
                    ActionButton(store.visible ? "eye" : "eye.slash",store.visible ? "隐藏敏感字段" : "显示序列号、地址等敏感字段",active:store.visible) {
                        store.visible.toggle()
                        store.notify(store.visible ? "已显示敏感字段" : "已隐藏敏感字段")
                    }
                    if store.loading.isEmpty {
                        ActionButton("arrow.clockwise", "刷新全部硬件  ⌘R") { store.reload() }
                    } else {
                        ProgressView().controlSize(.small).frame(width:32,height:32).help("正在读取 " + store.loading.map(\.label).sorted().joined(separator:"、"))
                    }
                    Menu {
                        Button("硬件快照（JSON，隐藏敏感字段）") { store.export(.json, monitor:meter) }.disabled(!store.loading.isEmpty)
                        Button("硬件报告（文本，隐藏敏感字段）") { store.export(.report, monitor:meter) }.disabled(!store.loading.isEmpty)
                        Divider()
                        Button("功耗记录（CSV）") { store.export(.csv, monitor:meter) }
                    } label: {
                        HStack(spacing:7) { Image(systemName:"square.and.arrow.up"); Text("导出") }
                        .font(.system(size:13,weight:.medium)).foregroundColor(blueInk)
                        .padding(.horizontal,10).frame(height:32).surface(blueInk.opacity(0.095),in:RoundedRectangle(cornerRadius:9))
                    }.menuStyle(BorderlessButtonMenuStyle()).hideIndicator().fixedSize()
                }.padding(.horizontal,24).frame(height:72)
                if searchActive {
                    SearchPane(query:store.query)
                } else {
                    switch store.tab {
                    case .overview: Overview(monitor:meter)
                    case .live: LivePane(monitor:meter)
                    default: Browser(area:store.tab).id(store.tab)
                    }
                }
            }.background(paper)
        }.frame(minWidth:1030,minHeight:645).ignoresSafeArea()
        .overlay(Group {
            if let toast = store.toast {
                Text(toast).font(.system(size:13,weight:.medium)).padding(.horizontal,17).padding(.vertical,10)
                    .surface(tile,in:Capsule()).shadow(color:.black.opacity(0.18),radius:8,y:2).padding(.bottom,24)
                    .allowsHitTesting(false)
            }
        },alignment:.bottom)
        .onReceive(NotificationCenter.default.publisher(for:.focusSearch)) { _ in searching = true }
    }
    @ViewBuilder func navigation(_ title: String?, _ tabs: [Area]) -> some View {
        if let title {
            Text(title).font(.system(size:11,weight:.medium)).foregroundColor(muted)
                .padding(.leading,12).padding(.top,15).padding(.bottom,4)
        }
        ForEach(tabs) { a in
            let on = store.tab == a && !searchActive
            Button {
                searching = false
                store.go(a)
            } label: {
                HStack(spacing:10) {
                    Image(systemName:a.icon).font(.system(size:15,weight:.medium)).frame(width:21)
                        .foregroundColor(on ? blueInk : muted)
                    Text(a.label).font(.system(size:14,weight:on ? .semibold : .regular))
                    Spacer()
                    if store.loading.contains(a) {
                        Circle().fill(muted.opacity(0.45)).frame(width:5,height:5)
                    }
                }.foregroundColor(on ? blueInk : Color.primary).padding(.horizontal,11).frame(height:36)
            }.buttonStyle(HitStyle(on:on))
        }
    }
}
struct SideStatus: View {
    @ObservedObject var monitor: Monitor
    @EnvironmentObject var store: Inventory
    var body: some View {
        Button { store.go(.live) } label: {
            VStack(alignment:.leading,spacing:7) {
                HStack(spacing:7) {
                    Circle().fill(monitor.paused || monitor.last.system == nil ? accentOrange : mintInk).frame(width:7,height:7)
                    Text(monitor.paused ? "已暂停采样" : (monitor.last.system == nil ? (monitor.series.isEmpty ? "等待功耗数据" : "整机功耗不可用") : "整机功耗")).finePrint()
                }
                HStack(alignment:.lastTextBaseline,spacing:4) {
                    Text(formatted(monitor.last.system)).font(.system(size:22,weight:.semibold,design:.rounded)).stableDigits()
                    Text("W").finePrint()
                    Spacer()
                    Image(systemName:"waveform.path.ecg").font(.system(size:17)).foregroundColor(mintInk)
                }
            }.padding(.horizontal,11).padding(.vertical,10)
        }.buttonStyle(HitStyle()).padding(10)
    }
}
