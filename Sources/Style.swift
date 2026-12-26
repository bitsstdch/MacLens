// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import SwiftUI
// Select the property wrapper on SDKs that also expose a State macro.
typealias LocalState<Value> = SwiftUI.State<Value>
import AppKit

func adaptive(_ a: UInt32, _ b: UInt32) -> Color {
    Color(NSColor(name: nil) { appearance in
        let rgb = appearance.bestMatch(from: [.darkAqua,.aqua]) == .darkAqua ? b : a
        return NSColor(srgbRed: CGFloat(rgb >> 16)/255, green: CGFloat((rgb >> 8)&255)/255, blue: CGFloat(rgb&255)/255, alpha: 1)
    })
}
let paper = adaptive(0xF5F7FA,0x191B20)
let tile = adaptive(0xFFFFFF,0x23262D)
let rail = adaptive(0xE9EDF3,0x20232A)
let blueInk = adaptive(0x1562C8,0x6FAEFF)
let mintInk = adaptive(0x007F69,0x4CD8BA)
let muted = adaptive(0x596778,0xA4B0BE)
let strokeColor = Color.primary.opacity(0.082)
let accentOrange = adaptive(0xB15B12,0xF8B871)

extension Area {
    var ink: Color {
        switch self {
        case .thunderbolt: return adaptive(0x7256C4,0xBAA5FF)
        case .peripherals: return adaptive(0x9C4893,0xE89CDF)
        case .live, .power, .network: return mintInk
        case .storage: return accentOrange
        default: return blueInk
        }
    }
}
func formatted(_ value: Double?, _ digits: Int = 1, _ unit: String = "") -> String {
    guard let n = value, n.isFinite else { return "—" }
    return String(format: "%.*f", digits, n) + (unit.isEmpty ? "" : " " + unit)
}
func timeLabel(_ date: Date) -> String {
    let t = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute, .second], from: date)
    return String(format: "%02d:%02d:%02d", t.hour ?? 0, t.minute ?? 0, t.second ?? 0)
}
struct Glyph: View {
    var icon: String
    var ink: Color
    var size: CGFloat
    init(_ icon: String, _ ink: Color = blueInk, _ size: CGFloat = 32) {
        self.icon = icon; self.ink = ink; self.size = size
    }
    var body: some View {
        Image(systemName: NSImage(systemSymbolName: icon, accessibilityDescription: nil) == nil ? "circle.hexagonpath" : icon)
            .font(.system(size: size * 0.47,weight: .medium))
            .foregroundColor(ink).frame(width:size,height:size)
            .surface(ink.opacity(0.10),in:RoundedRectangle(cornerRadius:size * 0.28))
    }
}
struct Tag: View {
    var text: String
    var ink: Color
    init(_ text: String, _ ink: Color = blueInk) { self.text = text; self.ink = ["空闲","未连接","未启用","未插入"].contains(text) ? muted : ink }
    var body: some View {
        if !text.isEmpty {
            Text(text).font(.system(size:11,weight:.medium)).stableDigits()
                .foregroundColor(ink).lineLimit(1)
                .padding(.vertical,4).padding(.horizontal,7)
                .surface(ink.opacity(0.09),in:RoundedRectangle(cornerRadius:6))
                .help(text)
        }
    }
}
extension View {
    func card(_ padding: CGFloat = 18) -> some View {
        self.padding(padding).surface(tile,in:RoundedRectangle(cornerRadius:15))
            .overlay(RoundedRectangle(cornerRadius:15).stroke(strokeColor,lineWidth:1))
    }
    func finePrint() -> some View { self.font(.system(size:12)).foregroundColor(muted) }
    func cardTitle() -> some View { self.font(.system(size:15,weight:.semibold)) }
}
struct HitStyle: ButtonStyle {
    var on = false
    var tintColor = blueInk
    var radius: CGFloat = 9
    func makeBody(configuration: Configuration) -> some View {
        HoverBody(configuration: configuration, on: on, color: tintColor, radius: radius)
    }
    struct HoverBody: View {
        var configuration: ButtonStyleConfiguration
        var on: Bool
        var color: Color
        var radius: CGFloat
        @LocalState private var hover = false
        func colorOpacity() -> Double {
            if configuration.isPressed { return 0.2 }
            return on ? 0.13 : (hover ? 0.07 : 0)
        }
        var body: some View {
            configuration.label.contentShape(Rectangle())
                .surface((on ? color : Color.primary).opacity(colorOpacity()),in:RoundedRectangle(cornerRadius: radius))
                .onHover { hover = $0 }
        }
    }
}
struct ActionButton: View {
    var name: String
    var hint: String
    var active = false
    let action: () -> Void
    init(_ name: String, _ hint: String, active: Bool = false, action: @escaping ()->Void) {
        self.name = name; self.hint = hint; self.active = active; self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName:name).font(.system(size:15,weight:.medium))
                .frame(width:32,height:32).foregroundColor(active ? blueInk : muted)
        }.buttonStyle(HitStyle(on: active)).help(hint).accessibility(label: Text(hint))
    }
}
struct LoadingView: View {
    let area: Area
    @EnvironmentObject private var store: Inventory
    var body: some View {
        VStack(spacing:14) {
            if store.loading.contains(area) {
                ProgressView().controlSize(.small)
                Text("正在读取" + area.label).finePrint()
            } else {
                Glyph(area.icon,area.ink,44)
                Text("系统未返回可用的" + area.label + "信息").foregroundColor(muted)
                Button("重新读取") { store.reload([area]) }
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
}
extension Notification.Name {
    static let focusSearch = Notification.Name("FocusSearch")
}
