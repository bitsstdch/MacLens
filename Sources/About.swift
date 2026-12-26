// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import AppKit
import SwiftUI

enum AboutPage: Hashable { case overview, license }

final class AboutModel: ObservableObject {
    @Published var page = AboutPage.overview
    let title: String
    let version: String
    let credit: String
    let copyright: String
    let licenseID: String
    let license: String?

    init(bundle: Bundle = .main) {
        func value(_ key: String) -> String { bundle.object(forInfoDictionaryKey: key) as? String ?? "—" }
        title = value("CFBundleDisplayName")
        version = value("CFBundleShortVersionString") + " (" + value("CFBundleVersion") + ")"
        credit = "由 " + value("MacLensDeveloper") + " 开发"
        copyright = value("NSHumanReadableCopyright")
        licenseID = value("MacLensLicense")
        license = bundle.url(forResource: "LICENSE", withExtension: nil).flatMap {
            try? String(contentsOf: $0, encoding: .utf8)
        }
    }
}

@MainActor
final class AboutPanel {
    private(set) var window: NSWindow?
    private(set) lazy var model = AboutModel()

    func show(_ page: AboutPage) {
        model.page = page
        if window == nil {
            let panel = NSWindow(contentRect: NSRect(origin: .zero, size: AboutView.size),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.title = "关于 " + model.title
            panel.contentView = NSHostingView(rootView: AboutView(model: model) { [weak panel] in
                panel?.close()
            })
            panel.center()
            window = panel
        }
        #if DIAGNOSTICS
        window?.alphaValue = 0
        window?.orderBack(nil)
        #else
        window?.makeKeyAndOrderFront(nil)
        #endif
    }
}

private struct AboutView: View {
    static let size = NSSize(width: 656, height: 500)
    @ObservedObject var model: AboutModel
    var close: () -> Void
    @LocalState private var copied = false

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 78, height: 78)
                    .accessibility(hidden: true)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(model.title).font(.system(size: 24, weight: .semibold))
                        Text(model.version).finePrint()
                    }
                    Text(model.credit).font(.system(size: 15)).selectableText()
                }
                Spacer()
                Tag(model.licenseID, mintInk)
            }
            Picker("关于 Mac 透视", selection: $model.page) {
                Text("关于").tag(AboutPage.overview)
                Text("开源许可").tag(AboutPage.license)
            }.pickerStyle(SegmentedPickerStyle()).labelsHidden().frame(width: 238)
            Group {
                if model.page == .overview { overview } else { license }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 12) {
                Text(model.copyright).finePrint().selectableText()
                Spacer()
                if model.page == .overview {
                    Button("查看开源许可") { model.page = .license }
                } else if let text = model.license {
                    Button(copied ? "已复制" : "复制许可全文") {
                        let board = NSPasteboard.general
                        board.clearContents()
                        copied = board.setString(text, forType: .string)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    }
                }
                Button("完成", action: close).keyboardShortcut(.defaultAction)
            }
        }.padding(22)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(paper).onExitCommand(perform: close)
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 0) {
            row("cpu", blueInk, "只读硬件采集",
                "从 IOKit 和系统报告读取 USB 与雷电拓扑。插拔设备后自动更新。按 ⌘R 可立即刷新硬件与网络状态。")
            Divider()
            row("waveform.path.ecg", mintInk, "实时功耗",
                "默认每 2 秒采样一次，读数取决于机型和系统支持的传感器。记录在内存中最多保留 6 小时，退出前可导出为 CSV。")
            Divider()
            row("lock.shield", Area.thunderbolt.ink, "本机隐私",
                "序列号和地址等敏感字段默认隐藏。即使在界面中显示这些字段，导出的硬件报告和 JSON 快照也会隐藏已标记的内容。")
        }.padding(.horizontal, 6).card(12)
    }

    private func row(_ icon: String, _ ink: Color, _ title: String, _ message: String) -> some View {
        HStack(spacing: 14) {
            Glyph(icon, ink, 36)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(message).font(.system(size: 13)).foregroundColor(muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var license: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("项目源码采用 Apache License, Version 2.0").font(.system(size: 14, weight: .semibold))
            if let text = model.license {
                LicenseText(text: text).frame(maxWidth: .infinity, maxHeight: .infinity).card(6)
            } else {
                Text("无法读取应用内的 LICENSE，请查看源码包根目录的 LICENSE 文件。")
                    .frame(maxWidth: .infinity, maxHeight: .infinity).card()
            }
            Text("Apple 系统框架与随附的 Swift 兼容运行库各自适用其原有许可条款。").finePrint()
        }
    }
}

// A read-only native text view supports keyboard selection and copying on Big Sur.
private struct LicenseText: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        if let view = scroll.documentView as? NSTextView {
            view.drawsBackground = false
            view.isEditable = false
            view.isSelectable = true
            view.isRichText = false
            view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            view.textColor = .labelColor
            view.textContainerInset = NSSize(width: 4, height: 6)
            view.string = text
        }
        return scroll
    }
    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}
