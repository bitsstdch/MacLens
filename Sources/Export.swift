// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import AppKit
import Foundation
import UniformTypeIdentifiers

enum ExportKind: Sendable {
    case json, report, csv

    fileprivate var fileType: UTType {
        switch self { case .json: return .json; case .report: return .plainText; case .csv: return .commaSeparatedText }
    }
    fileprivate var fileName: String {
        switch self { case .json: return "硬件快照.json"; case .report: return "硬件报告.txt"; case .csv: return "功耗记录.csv" }
    }
}

private let masked = "〔已隐藏〕"

// Apply the privacy policy to a separate tree. Also remove sensitive strings
// repeated elsewhere (e.g. a device name repeated in a driver or a port list).
private struct SnapshotFilter {
    let patterns: [NSRegularExpression]
    init(_ sections: [Area: SectionData]) throws {
        var hidden = Set<String>()
        for section in sections.values {
            for device in section.items {
                for group in device.node.groups {
                    for field in group.fields where field.isPrivate {
                        // Volume aliases and short numeric codes are masked in their own fields.
                        // Global replacement of "Data", "1", etc. would damage public metadata.
                        if field.name == "型号标识" || field.name.contains("卷名") || group.title == "物理分区" && field.name == "名称" { continue }
                        for part in field.value.split(whereSeparator: \.isNewline) {
                            let s = part.trimmingCharacters(in: .whitespacesAndNewlines)
                            let named = field.name.contains("名称") || field.name.contains("设备名")
                            guard s.count >= 6 || (named && s.count >= 2 && !s.allSatisfy(\.isNumber)) else { continue }
                            if s.utf8.count <= 1024 { hidden.insert(s) }
                        }
                    }
                }
            }
        }
        let base = [
            #"/Users/[^/\s]+"#,
            #"\b[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}\b"#,
            #"\b(?:[\da-f]{2}[:-]){5}[\da-f]{2}\b"#,
            #"[\w.+-]{1,100}@[\w.-]{1,150}\.[A-Za-z]{2,}"#,
            #"[^\n/→·]{1,90}?(?:['’]s\s+|的\s*)(?:AirPods|iPhone|iPad|iPod|MacBook|Apple Watch|耳机|键盘|鼠标)"#
        ]
        // Limit pattern size even if a descriptor contains a large binary dump.
        var compiled = [try NSRegularExpression(pattern: base.joined(separator: "|"), options: .caseInsensitive)]
        var chunk = [String]()
        var size = 0
        for s in hidden.sorted(by: { $0.utf8.count > $1.utf8.count }) {
            let literal = NSRegularExpression.escapedPattern(for: s)
            let term = s.count < 6 ? "(?<![a-z0-9])" + literal + "(?![a-z0-9])" : literal
            if size + term.utf8.count > 6000 {
                compiled.append(try NSRegularExpression(pattern: chunk.joined(separator: "|"), options: .caseInsensitive))
                chunk = []
                size = 0
            }
            chunk.append(term)
            size += term.utf8.count
        }
        if !chunk.isEmpty {
            compiled.append(try NSRegularExpression(pattern: chunk.joined(separator: "|"), options: .caseInsensitive))
        }
        patterns = compiled
    }

    func clean(_ s: String) -> String {
        if s.isEmpty { return "" }
        var value = s
        for (index, pattern) in patterns.enumerated() {
            if index == 0 && !s.contains(where: { "/-:@'’的".contains($0) }) { continue }
            value = pattern.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: masked)
        }
        return value
    }

    func node(_ n: HWNode) -> HWNode {
        let groups = n.groups.map { g in
            HWGroup(clean(g.title), g.fields.map { f in
                HWField(clean(f.name), f.isPrivate ? masked : clean(f.value), sensitive: f.isPrivate)
            })
        }
        return HWNode(clean(n.title), subtitle: clean(n.subtitle), icon: clean(n.icon), badge: clean(n.badge),
                      groups: groups, children: n.children.map(node))
    }
}

private struct ExportSection: Encodable {
    let id: Area
    let label: String
    let capturedAt: Date?
    let roots: [HWNode]
}

private struct ExportMetric: Encodable {
    let label: String
    let currentW: Double?
    let meanW: Double?
    let minimumW: Double?
    let peakW: Double?
    let validSeconds: Double
    let energyWh: Double?

    init(_ meter: Meter, _ series: [PowerSample], _ seconds: Int) {
        let stats = PowerStats(series, meter, seconds: seconds)
        label = meter.rawValue
        currentW = stats.current
        meanW = stats.avg
        minimumW = stats.minimum
        peakW = stats.peak
        validSeconds = stats.duration
        energyWh = stats.wattHours
    }
}

private struct ExportPower: Encodable {
    let windowSeconds: Int
    let latest: PowerSample?
    let statistics: [ExportMetric]
}

private struct ExportSnapshot: Encodable {
    let generatedAt: Date
    let redacted = true
    let sections: [ExportSection]
    let power: ExportPower

    func text() -> Data {
        let clock = ISO8601DateFormatter()
        func number(_ value: Double?, _ unit: String) -> String {
            guard let value, value.isFinite else { return "—" }
            return String(format: "%.3f", value) + " " + unit
        }
        var lines = [
            "Mac 透视  ·  硬件报告",
            "生成于 \(clock.string(from: generatedAt))（UTC）",
            "敏感字段已隐藏。各分区按独立采集时间记录。",
            "", "实时功耗  /  最近 \(power.windowSeconds) 秒"
        ]
        if let last = power.latest {
            lines.append("末次采样  \(clock.string(from: last.date))  \(last.source)")
            if !last.note.isEmpty { lines.append(last.note) }
            if let src = last.cpuSource {
                lines.append("CPU 来源  " + src)
                if let count = last.cpuProcessCount { lines.append("CPU 估算覆盖 \(count) 个可读进程") }
            }
            lines.append("平均功率按有效时长加权，跳过暂停、休眠与缺测间隔。" + ((last.batteryInstalled ?? (last.percent != nil)) ? "电池净功率为正表示充电。" : ""))
            for row in power.statistics {
                lines.append("  \(row.label)    最新 \(number(row.currentW,"W"))    平均 \(number(row.meanW,"W"))    峰值 \(number(row.peakW,"W"))    有效 \(number(row.validSeconds,"s"))")
            }
            if let pct = last.percent { lines.append("  电池电量    " + number(pct,"%")) }
            if let temp = last.cpuTemperature { lines.append("  温度 " + (last.temperatureKey ?? "") + "    " + number(temp,"°C")) }
            if !last.fans.isEmpty { lines.append("  风扇转速    " + last.fans.map { number($0,"rpm") }.joined(separator: "  ·  ")) }
        } else { lines.append("尚无采样。") }

        func line(_ value: String) -> String { value.components(separatedBy: .newlines).joined(separator: "  ·  ") }
        func append(_ group: [HWNode], path: String) {
            let pad = String(repeating: "  ", count: path.filter { $0 == "." }.count)
            for (i, node) in group.enumerated() {
                let number = path + String(i + 1)
                let header = [node.title, node.subtitle, node.badge].filter { !$0.isEmpty }.map(line).joined(separator: "  ·  ")
                lines += ["", pad + number + "  " + header]
                for g in node.groups where !g.fields.isEmpty {
                    lines.append(pad + "  〈" + line(g.title) + "〉")
                    for f in g.fields {
                        let v = f.value.components(separatedBy: .newlines).joined(separator: "\n" + pad + "      ")
                        lines.append(pad + "    " + line(f.name) + "    " + v)
                    }
                }
                append(node.children, path: number + ".")
            }
        }
        for (i, section) in sections.enumerated() {
            lines += ["", String(repeating: "─", count: 48),
                      "\(i + 1)  \(section.label)    " + (section.capturedAt.map(clock.string(from:)) ?? "尚未采集")]
            if section.roots.isEmpty { lines.append("未返回可用硬件数据。") }
            append(section.roots, path: "\(i + 1).")
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }
}

private func exportSamples(_ samples: [PowerSample]) -> Data {
    let clock = ISO8601DateFormatter()
    clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let fans = samples.map { $0.fans.count }.max() ?? 0
    let header = ["采样时间 (UTC)", "记录类型", "整机负载 (W)", "直流输入 (W)", "电池净功率 (W，正值充电)",
                  "CPU (W)", "GPU (W)", "DRAM (W)", "ANE (W)", "电池电量 (%)", "外接供电", "温度 (°C)", "温度传感器"]
        + (0..<fans).map { "风扇 \($0 + 1) (rpm)" } + ["整机读数来源", "备注", "CPU 可读进程估算 (W)", "CPU 来源", "匹配进程数"]
    var body = "\u{FEFF}" + header.joined(separator: ",") + "\r\n"
    func numeric(_ x: Double?) -> String {
        guard let x, x.isFinite else { return "" }
        return String(x)
    }
    // Escape text separately from numbers so signed battery measurements stay numeric.
    func quoted(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "\u{0}", with: "")
        let leading = s.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)).first
        if let leading, "=+@-＝＋＠－".contains(leading) { s = "'" + s }
        return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
    for s in samples {
        let values = [s.system,s.input,s.battery,s.cpu,s.gpu,s.dram,s.ane,s.percent]
        let gap = s.cpuProcessEstimate == nil && s.source.isEmpty && s.note.isEmpty && s.fans.isEmpty && s.external == nil && s.cpuTemperature == nil && values.allSatisfy { $0 == nil }
        var row = [clock.string(from: s.date), gap ? "采样间隔" : "采样"]
        row += values.map(numeric)
        row += [s.external.map { $0 ? "是" : "否" } ?? "", numeric(s.cpuTemperature),quoted(s.temperatureKey ?? "")]
        row += (0..<fans).map { $0 < s.fans.count ? numeric(s.fans[$0]) : "" }
        row += [quoted(s.source), quoted(s.note)]
        row += [numeric(s.cpuProcessEstimate), quoted(s.cpuSource ?? ""), s.cpuProcessCount.map(String.init) ?? ""]
        body += row.joined(separator: ",") + "\r\n"
    }
    return Data(body.utf8)
}

/// Pure snapshot encoder: no I/O and no dependency on the UI's privacy toggle.
func exportData(_ format: ExportKind, data: [Area: SectionData], samples: [PowerSample], period: Int, at: Date = Date()) throws -> Data {
    if format == .csv { return exportSamples(samples) }
    let filter = try SnapshotFilter(data)
    let sections = Area.hardware.map { area in
        ExportSection(id: area, label: area.label, capturedAt: data[area]?.date,
                      roots: data[area]?.roots.map(filter.node) ?? [])
    }
    var latest = samples.last
    if let s = latest {
        latest?.source = filter.clean(s.source)
        latest?.note = filter.clean(s.note)
    }
    let stats = TelemetryChannels(samples).available.map { ExportMetric($0, samples, period) }
    let power = ExportPower(windowSeconds: period, latest: latest, statistics: stats)
    let snapshot = ExportSnapshot(generatedAt: at, sections: sections, power: power)
    if format == .report { return snapshot.text() }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(snapshot)
}

extension Inventory {
    @MainActor func export(_ format: ExportKind, monitor: Monitor) {
        if format == .csv && monitor.series.isEmpty { notify("尚无功耗样本，请稍后再试"); return }
        if format != .csv && !loading.isEmpty { notify("硬件采集中，请稍后再试"); return }
        let panel = NSSavePanel()
        panel.title = "导出" + format.fileName
        panel.nameFieldStringValue = "Mac透视-" + format.fileName
        panel.allowedContentTypes = [format.fileType]
        panel.canCreateDirectories = true
        panel.message = format == .csv ? "导出当前保留的全部功耗样本。时间为 UTC，缺失值留空。"
              : "始终隐藏已标记的敏感字段。分享前请检查硬件型号、外设和驱动信息。"
        let save: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            let data = self.data
            let samples = monitor.series
            let period = monitor.period
            let now = Date()
            Task { @MainActor in
                do {
                    try await Task.detached(priority: .userInitiated) {
                        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
                        guard url.isFileURL, !["/System/", "/Library/", "/bin/", "/sbin/", "/usr/", "/private/etc/", "/private/var/db/"].contains(where: path.hasPrefix) else {
                            throw CocoaError(.fileWriteNoPermission)
                        }
                        let bytes = try exportData(format, data: data, samples: samples, period: period, at: now)
                        try bytes.write(to: url, options: .atomic)
                    }.value
                    self.notify("已保存 " + url.lastPathComponent)
                } catch {
                    let alert = NSAlert()
                    alert.messageText = "无法保存" + format.fileName
                    alert.informativeText = error.localizedDescription
                    alert.alertStyle = .warning
                    alert.runModal()
                }
            }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: save) }
        else { panel.begin(completionHandler: save) }
    }
}
