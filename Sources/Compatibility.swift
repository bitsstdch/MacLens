// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import SwiftUI
import AppKit

// Build all sections for the first arm64 release. Keep newer UI APIs behind availability checks.
extension View {
    func surface<S: Shape>(_ color: Color, in shape: S) -> some View {
        self.background(shape.fill(color))
    }
    @ViewBuilder func stableDigits() -> some View {
        if #available(macOS 12, *) { self.monospacedDigit() } else { self }
    }
    @ViewBuilder func selectableText() -> some View {
        if #available(macOS 12, *) { self.textSelection(.enabled) } else { self }
    }
    @ViewBuilder func hideIndicator() -> some View {
        if #available(macOS 12, *) { self.menuIndicator(.hidden) } else { self }
    }
    @ViewBuilder func trackPlotHover(_ x: Binding<CGFloat?>) -> some View {
        if #available(macOS 14, *) {
            self.onContinuousHover { phase in
                switch phase {
                case .active(let p): x.wrappedValue = p.x
                case .ended: x.wrappedValue = nil
                }
            }
        } else { self }
    }
    @ViewBuilder func focusField(_ focused: Binding<Bool>, global: Bool = false) -> some View {
        if #available(macOS 12, *) {
            self.modifier(NativeSearchFocus(requested:focused))
        } else {
            self.onChange(of:focused.wrappedValue) { active in
                if active {
                    LegacySearchFocus.activate(first:global)
                    DispatchQueue.main.async { focused.wrappedValue = false }
                }
            }.onAppear { if !global { LegacySearchFocus.activate(first:false) } }
        }
    }
}

@available(macOS 12, *)
private struct NativeSearchFocus: ViewModifier {
    @Binding var requested: Bool
    @FocusState private var editing: Bool
    func body(content: Content) -> some View {
        content.focused($editing).onAppear { if requested { editing = true } }
            .onChange(of:requested) { editing = $0 }
            .onChange(of:editing) { requested = $0 }
    }
}

private enum LegacySearchFocus {
    @MainActor static func activate(first: Bool) {
        DispatchQueue.main.async {
            guard let view = NSApp.keyWindow?.contentView else { return }
            func fields(_ v: NSView) -> [NSTextField] {
                if let field = v as? NSTextField, field.isEditable { return [field] }
                return v.subviews.flatMap { fields($0) }
            }
            let list = fields(view)
            let target = first ? list.first : list.last
            target?.selectText(nil)
        }
    }
}

struct CompatiblePlot: View {
    let samples: [PowerSample]
    let meter: Meter
    let start: Date
    let span: Double
    let bottom: Double
    let top: Double
    let average: Double?
    let color: Color
    var body: some View {
        VStack(spacing:4) {
            HStack(spacing:5) {
                VStack(alignment:.trailing) {
                    Text(formatted(top))
                    Spacer()
                    Text(formatted(bottom))
                }.finePrint().frame(width:48)
                GeometryReader { proxy in
                    let size = proxy.size
                    ZStack {
                        Path { p in
                            for i in 0...2 {
                                let h = size.height * CGFloat(i) / 2
                                p.move(to:CGPoint(x:0,y:h))
                                p.addLine(to:CGPoint(x:size.width,y:h))
                            }
                        }.stroke(strokeColor,lineWidth:1)
                        if let average {
                            Path { p in
                                let y = size.height * ((top-average)/(top-bottom))
                                p.move(to:CGPoint(x:0,y:y))
                                p.addLine(to:CGPoint(x:size.width,y:y))
                            }.stroke(color.opacity(0.55),style:StrokeStyle(lineWidth:1,dash:[4,4]))
                        }
                        Path { path in
                            var penDown = false
                            for s in samples {
                                guard let w = s[keyPath:meter.key] else { penDown = false; continue }
                                let pt = CGPoint(x:size.width * (s.date.timeIntervalSince(start)/span),
                                                 y:size.height * ((top-w)/(top-bottom)))
                                if penDown { path.addLine(to:pt) }
                                else { path.move(to:pt); path.addLine(to:pt) }
                                penDown = true
                            }
                        }.stroke(color,style:StrokeStyle(lineWidth:2,lineCap:.round,lineJoin:.round))
                    }
                }
            }
            HStack {
                Text(timeLabel(start)); Spacer()
                Text(timeLabel(start.addingTimeInterval(span)))
            }.finePrint().padding(.leading,53)
        }
    }
}
