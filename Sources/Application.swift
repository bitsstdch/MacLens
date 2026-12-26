// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import AppKit
import SwiftUI

@main
@MainActor
final class MacLens: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private let about = AboutPanel()
    private let store = Inventory()
    private let monitor = Monitor()
    static func main() {
        let app = NSApplication.shared
        let delegate = MacLens()
        app.delegate = delegate
        #if DIAGNOSTICS
        app.setActivationPolicy(.accessory)
        #else
        app.setActivationPolicy(.regular)
        #endif
        withExtendedLifetime(delegate) { app.run() }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = menu()
        #if DIAGNOSTICS
        if CommandLine.arguments.contains("--about-only") {
            validateAbout(about)
            return
        }
        #endif
        let bounds = NSScreen.main?.visibleFrame.size ?? NSSize(width:1320,height:900)
        let size = NSSize(width:max(1030,min(bounds.width-52,1240)),height:max(645,min(bounds.height-48,840)))
        let shell = MainView(meter:monitor).environmentObject(store).environment(\.locale, Locale(identifier:"zh_CN"))
        let view = NSHostingView(rootView:shell)
        let w = NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:[.titled,.closable,.resizable,.miniaturizable,.fullSizeContentView],backing:.buffered,defer:false)
        w.title = "Mac 透视"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = true
        w.contentMinSize = NSSize(width:1030,height:645)
        w.isReleasedWhenClosed = false
        w.contentView = view
        w.center()
        window = w
        store.start()
        monitor.start(store)
        #if DIAGNOSTICS
        validate(w,store,monitor)
        #else
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
        #endif
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
    @objc private func refresh(_ sender: Any?) { store.reload() }
    @objc private func search(_ sender: Any?) { NotificationCenter.default.post(name:.focusSearch,object:nil) }
    @objc private func choose(_ sender: NSMenuItem) {
        if Area.allCases.indices.contains(sender.tag) { store.go(Area.allCases[sender.tag]) }
    }
    @objc private func pause(_ sender: Any?) { monitor.pause() }
    @objc private func mask(_ sender: Any?) {
        store.visible.toggle()
        store.notify(store.visible ? "已显示敏感字段" : "已隐藏敏感字段")
    }
    @objc func info(_ sender: Any?) { about.show(.overview) }
    @objc private func license(_ sender: Any?) { about.show(.license) }
    func menu() -> NSMenu {
        let bar = NSMenu()
        func group(_ name: String) -> NSMenu {
            let branch = NSMenuItem()
            bar.addItem(branch)
            let submenu = NSMenu(title:name)
            branch.submenu = submenu
            return submenu
        }
        let app = group("Mac 透视")
        app.addItem(withTitle:"关于 Mac 透视",action:#selector(info(_:)),keyEquivalent:"").target = self
        app.addItem(withTitle:"开源许可…",action:#selector(license(_:)),keyEquivalent:"").target = self
        app.addItem(.separator())
        app.addItem(withTitle:"隐藏 Mac 透视",action:#selector(NSApp.hide(_:)),keyEquivalent:"h")
        app.addItem(withTitle:"退出 Mac 透视",action:#selector(NSApp.terminate(_:)),keyEquivalent:"q")
        let edit = group("编辑")
        for (label, action, key) in [("撤销","undo:","z"),("重做","redo:","Z"),("剪切","cut:","x"),("复制","copy:","c"),("粘贴","paste:","v"),("全选","selectAll:","a")] {
            edit.addItem(withTitle:label,action:Selector(action),keyEquivalent:key)
        }
        edit.addItem(.separator())
        edit.addItem(withTitle:"查找硬件",action:#selector(search(_:)),keyEquivalent:"f").target = self
        let view = group("查看")
        view.addItem(withTitle:"刷新全部硬件",action:#selector(refresh(_:)),keyEquivalent:"r").target = self
        view.addItem(withTitle:"暂停或继续功耗采样",action:#selector(pause(_:)),keyEquivalent:"p").target = self
        view.addItem(withTitle:"显示或隐藏敏感字段",action:#selector(mask(_:)),keyEquivalent:"i").target = self
        view.addItem(.separator())
        for (i,area) in Area.allCases.enumerated() {
            let m = view.addItem(withTitle:area.label,action:#selector(choose(_:)),keyEquivalent:String((i+1)%10))
            m.tag = i; m.target = self
        }
        let win = group("窗口")
        win.addItem(withTitle:"最小化",action:#selector(NSWindow.performMiniaturize(_:)),keyEquivalent:"m")
        win.addItem(withTitle:"缩放",action:#selector(NSWindow.performZoom(_:)),keyEquivalent:"")
        win.addItem(withTitle:"关闭",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        NSApp.windowsMenu = win
        return bar
    }
}
