// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

struct PowerPlot: View {
    let samples: [PowerSample]
    let meter: Meter
    let seconds: Int
    let ink: Color
    var compact = false
    @LocalState private var hoverX: CGFloat?
    var body: some View {
        let end = samples.last?.date ?? Date()
        let span = min(Double(seconds),max(10,end.timeIntervalSince(samples.first?.date ?? end)))
        let start = end.addingTimeInterval(-span)
        let range = samples.suffix(Int(span / 0.2) + 2).filter { $0.date >= start }
        let points = range.compactMap { $0[keyPath:meter.key] }
        let delta = max(0.1,(points.max() ?? 1) - min(0, points.min() ?? 0))
        let base = pow(10.0,floor(log10(delta)))
        let stride = max(base / 4,ceil(delta / base * 2) * base / 4)
        let y0 = floor(min(0,points.min() ?? 0)/stride)*stride
        let y1 = max(y0 + stride,ceil(max(0,points.max() ?? 1)/stride + 0.03)*stride)
        let mean = PowerStats(samples,meter,seconds:seconds).avg
        Group {
        if #available(macOS 12, *) {
        Canvas { context, size in
            let left: CGFloat = 45
            let top: CGFloat = 12
            let width = max(1,size.width-left-7)
            let height = max(1,size.height-37)
            func x(_ date: Date) -> CGFloat { left + width * date.timeIntervalSince(start)/span }
            func y(_ value: Double) -> CGFloat { top + height*(1-(value-y0)/(y1-y0)) }
            let zero = y(0)
            for i in 0...2 {
                let value = y0+(y1-y0)*Double(i)*0.5
                let yPos = y(value)
                var p = Path()
                p.move(to:CGPoint(x:left,y:yPos))
                p.addLine(to:CGPoint(x:left+width,y:yPos))
                context.stroke(p,with:.color(strokeColor),lineWidth:1)
                let label = formatted(value, abs(value.rounded() - value) < 0.0001 ? 0 : (delta < 1 ? 2 : 1))
                context.draw(Text(label).font(.system(size:11).monospacedDigit()).foregroundColor(muted),at:CGPoint(x:left-10,y:yPos),anchor:.trailing)
                let date = start.addingTimeInterval(Double(i)*span/2)
                context.draw(Text(timeLabel(date)).font(.system(size:10).monospacedDigit()).foregroundColor(muted),at:CGPoint(x:x(date),y:size.height-7),anchor:i == 0 ? .leading : (i == 1 ? .center : .trailing))
            }
            if let mean {
                var p = Path()
                p.move(to:CGPoint(x:left,y:y(mean)))
                p.addLine(to:CGPoint(x:left+width,y:y(mean)))
                context.stroke(p, with:.color(ink.opacity(0.52)),style:StrokeStyle(lineWidth:1,dash:[4,4]))
            }
            var segment = [CGPoint]()
            func paint() {
                guard let first = segment.first,let last = segment.last else { return }
                var line = Path()
                line.move(to:first)
                for point in segment.dropFirst() { line.addLine(to:point) }
                var fill = line
                fill.addLine(to:CGPoint(x:last.x,y:zero))
                fill.addLine(to:CGPoint(x:first.x,y:zero))
                fill.closeSubpath()
                context.fill(fill,with:.linearGradient(Gradient(colors:[ink.opacity(0.25),ink.opacity(0.025)]), startPoint: CGPoint(x:0,y:top),endPoint:CGPoint(x:0,y:top+height)))
                context.stroke(line,with:.color(ink),style:StrokeStyle(lineWidth:2,lineCap:.round,lineJoin:.round))
                context.fill(Path(ellipseIn:CGRect(x:last.x-3.4,y:last.y-3.4,width:6.8,height:6.8)),with:.color(ink))
                segment.removeAll(keepingCapacity:true)
            }
            for sample in range {
                if let v = sample[keyPath:meter.key] {
                    segment.append(CGPoint(x:x(sample.date),y:y(v)))
                } else { paint() }
            }
            paint()
            if let hoverX, hoverX >= left, let nearest = range.min(by:{abs(x($0.date)-hoverX) < abs(x($1.date)-hoverX)}),
               let w = nearest[keyPath:meter.key], abs(x(nearest.date)-hoverX) < max(18, width*3/span) {
                let loc = CGPoint(x:x(nearest.date),y:y(w))
                var line = Path()
                line.move(to:CGPoint(x:loc.x,y:top))
                line.addLine(to:CGPoint(x:loc.x,y:top+height))
                context.stroke(line,with:.color(muted.opacity(0.6)),lineWidth:1)
                context.fill(Path(ellipseIn:CGRect(x:loc.x-4,y:loc.y-4,width:8,height:8)),with:.color(ink))
                let box = CGRect(x:min(left+width-152,max(left,loc.x-76)),y:loc.y > height*0.5 ? top+3 : height-18,width:152,height:26)
                context.fill(Path(roundedRect:box,cornerRadius:7),with:.color(Color.black.opacity(0.82)))
                context.draw(Text(timeLabel(nearest.date) + "   " + formatted(w,2,"W")).font(.system(size:12,weight:.medium)).foregroundColor(.white), at:CGPoint(x:box.midX,y:box.midY))
            }
        }
        .trackPlotHover($hoverX)
        } else {
            CompatiblePlot(samples:range, meter:meter, start:start, span:span, bottom:y0, top:y1, average:mean, color:ink)
        }
        }
        .overlay(Group { if points.isEmpty { Text(samples.count < 2 ? "正在读取传感器…" : "此通道暂无读数").finePrint().padding(6).background(tile) } })
        .frame(height:compact ? 134 : 192)
    }
}

struct LivePane: View {
    @ObservedObject var monitor: Monitor
    @EnvironmentObject private var store: Inventory
    var body: some View {
        let meter = monitor.meter
        let stats = monitor.stats(meter)
        let s = monitor.last
        ScrollView {
            VStack(alignment:.leading,spacing:16) {
                HStack(spacing:10) {
                    Circle().fill(monitor.paused ? accentOrange : mintInk).frame(width:7,height:7)
                    Text(monitor.paused ? "采样已暂停" : "每 2 秒采样").font(.system(size:13,weight:.medium))
                    Text(timeLabel(s.date)).finePrint()
                    Spacer()
                    Picker("",selection:$monitor.period) {
                        Text("1 分钟").tag(60)
                        Text("5 分钟").tag(300)
                        Text("30 分钟").tag(1800)
                        Text("6 小时").tag(21600)
                    }.labelsHidden().pickerStyle(SegmentedPickerStyle()).frame(width:302)
                    Button { monitor.pause() } label: {
                        Label(monitor.paused ? "继续" : "暂停",systemImage:monitor.paused ? "play.fill" : "pause.fill")
                    }
                }
                VStack(alignment:.leading,spacing:14) {
                    HStack(spacing:3) {
                        ForEach(monitor.capabilities.available) { m in
                            let active = meter == m
                            Button { monitor.meter = m } label: {
                                Text(m.rawValue).font(.system(size:13,weight:active ? .semibold : .regular))
                                    .foregroundColor(active ? mintInk : muted).padding(.horizontal,monitor.capabilities.available.count > 6 ? 6 : 12).frame(height:30)
                            }.buttonStyle(HitStyle(on:active,tintColor:mintInk))
                        }
                        Spacer()
                        Image(systemName:"line.diagonal").foregroundColor(mintInk).font(.caption)
                        Text("虚线为均值").finePrint()
                    }
                    HStack(spacing:14) {
                        reading(meter.component ? "最近区间 · W" : "瞬时 · W",stats.current,2,mintInk)
                        reading("平均 · W",stats.avg)
                        reading("峰值 · W",stats.peak)
                        reading("最低 · W",stats.minimum)
                        reading("累计 · Wh",stats.wattHours,3)
                    }.padding(.leading,6).padding(.top,3)
                    PowerPlot(samples:monitor.series,meter:meter,seconds:monitor.period,ink:mintInk)
                    HStack {
                        Text("有效时长 " + durationLabel(stats.duration) + "  ·  按采样间隔加权，跳过中断时段").finePrint()
                        Spacer()
                        Text(source(meter, s)).finePrint()
                    }
                }.card()
                HStack(alignment:.top,spacing:14) {
                    VStack(alignment:.leading,spacing:11) {
                        HStack {
                            Text("电源与芯片").cardTitle()
                            Spacer()
                            Text("最新").finePrint().frame(width:82,alignment:.trailing)
                            Text("区间平均").finePrint().frame(width:86,alignment:.trailing).padding(.trailing,21)
                        }
                        ForEach(monitor.capabilities.available) { m in
                            let mean = monitor.stats(m).avg
                            Button { monitor.meter = m } label: {
                                HStack(spacing:6) {
                                    Text(m.rawValue).foregroundColor(meter == m ? mintInk : Color.primary)
                                    Spacer()
                                    Text(formatted(s[keyPath:m.key],2,"W")).stableDigits().frame(width:82,alignment:.trailing)
                                    Text(formatted(mean,2,"W")).stableDigits().foregroundColor(muted).frame(width:86,alignment:.trailing)
                                    Image(systemName:"chevron.right").font(.caption).foregroundColor(muted)
                                }.padding(.horizontal,4).frame(height:21)
                            }.buttonStyle(HitStyle(on:meter == m,tintColor:mintInk,radius:5))
                        }
                        if let count = s.cpuProcessCount {
                            Text("CPU 估算来自 \(count) 个可读进程，未计入内核和受限任务，可能偏低。")
                                .font(.system(size:12)).foregroundColor(accentOrange).fixedSize(horizontal:false, vertical:true)
                        } else if s.cpu == nil, let status = s.cpuSource {
                            Text("CPU · " + status).finePrint()
                        }
                        if monitor.capabilities.available.count < 6 {
                            Divider()
                            Text("芯片分项为两次采样之间的均值。分项之和不能代替整机功率。").finePrint().lineSpacing(3).fixedSize(horizontal:false,vertical:true)
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading).card()
                    VStack(alignment:.leading,spacing:11) {
                        HStack {
                            Text("温度与运行状态").cardTitle()
                            Spacer()
                            Button("电源详情  ›") { store.go(.power) }.buttonStyle(PlainButtonStyle()).foregroundColor(blueInk)
                        }
                        if monitor.capabilities.hasBattery {
                            status("电池电量",formatted(s.percent,0,"%"),s.external.map { $0 ? "外接电源" : "电池供电" })
                        }
                        if let temp = s.cpuTemperature {
                            status("温度" + (s.temperatureKey.map { " · " + $0 } ?? ""), formatted(temp,1,"°C"))
                        }
                        status("macOS 热状态", monitor.usage.thermal)
                        if !s.fans.isEmpty {
                            status("风扇 · RPM",s.fans.map { formatted($0,0) }.joined(separator:"  /  "))
                        }
                        status("CPU 使用率",formatted(monitor.usage.busy,1,"%"))
                        status("活跃内存",formatted(monitor.usage.activeGiB,2,"GiB"))
                        status("固定内存（Wired）",formatted(monitor.usage.wiredGiB,2,"GiB"))
                        status("压缩器占用",formatted(monitor.usage.compressedGiB,2,"GiB"))
                    }.frame(maxWidth:.infinity,alignment:.leading).card()
                }
                Text(powerNotes(s)).finePrint().lineSpacing(3).fixedSize(horizontal:false,vertical:true)
            }.padding(.horizontal,24).padding(.bottom,22)
        }
    }
    private func source(_ meter: Meter, _ s: PowerSample) -> String {
        switch meter {
        case .cpuEstimate: return "CPU 估算 · 可读进程能量差"
        case .cpu: return s.cpu == nil ? "CPU 总量暂无读数" : (s.cpuSource ?? "CPU")
        case .gpu, .ane, .dram: return "IOReport · 能量差"
        default: return "整机来源  " + s.source
        }
    }
    func powerNotes(_ s: PowerSample) -> String {
        var text = "功耗来自 Mac 端传感器，插座功耗和外设独立用电另计。"
        if monitor.capabilities.hasBattery { text += "整机负载不含充电功率。电池正值为充电，负值为放电。" }
        return text + s.note + " 记录只保留最近 6 小时，退出后清空。"
    }
    func durationLabel(_ d: Double) -> String {
        if d >= 3600 { return String(format:"%d 小时 %d 分",Int(d)/3600,Int(d/60)%60) }
        if d >= 60 { return String(format:"%d 分 %d 秒",Int(d)/60,Int(d)%60) }
        return formatted(d,1,"秒")
    }
    func reading(_ name: String,_ value: Double?,_ digits: Int = 2,_ color: Color = .primary) -> some View {
        VStack(alignment:.leading,spacing:5) {
            Text(name).finePrint()
            Text(formatted(value,digits)).font(.system(size:26,weight:.semibold,design:.rounded))
                .foregroundColor(color).stableDigits().lineLimit(1).minimumScaleFactor(0.75)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
    func status(_ name: String,_ value: String,_ badge: String? = nil) -> some View {
        HStack {
            Text(name)
            Spacer()
            if let badge { Tag(badge, mintInk) }
            Text(value).stableDigits()
        }.frame(height:21)
    }
}
