// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation

struct HWField: Codable, Hashable, Sendable {
    var name: String
    var value: String
    var sensitive: Bool
    init(_ name: String, _ value: String, sensitive: Bool = false) {
        self.name = name
        self.value = value
        self.sensitive = sensitive
    }
}

struct HWGroup: Codable, Hashable, Sendable {
    var title: String
    var fields: [HWField]
    init(_ title: String, _ fields: [HWField]) {
        self.title = title
        self.fields = fields
    }
}

struct HWNode: Codable, Sendable {
    var title: String
    var subtitle: String
    var icon: String
    var badge: String
    var groups: [HWGroup]
    var children: [HWNode]
    init(_ title: String, subtitle: String = "", icon: String = "cpu", badge: String = "",
         groups: [HWGroup] = [], children: [HWNode] = []) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.badge = badge
        self.groups = groups
        self.children = children
    }
}

struct PowerSample: Codable, Sendable {
    var date = Date()
    var system: Double? = nil   // W, total load excluding battery charging
    var input: Double? = nil    // W, DC input
    var battery: Double? = nil  // W, positive charge, negative discharge
    var cpu: Double? = nil
    // Partial process accounting is never a measurement of the entire CPU.
    var cpuProcessEstimate: Double? = nil
    var cpuProcessCount: Int? = nil
    var cpuSource: String? = nil
    var gpu: Double? = nil
    var ane: Double? = nil
    var dram: Double? = nil
    var fans: [Double] = []
    var cpuTemperature: Double? = nil
    var percent: Double? = nil
    var external: Bool? = nil
    var source: String = ""
    var note: String = ""
    var batteryInstalled: Bool? = nil
    var temperatureKey: String? = nil
}

// Command utilities defined in ReadOnly.swift
// func runCommand(_ path: String, _ arguments: [String], timeout: Double = 20) -> Data?
// func profiler(_ type: String, timeout: Double = 25) -> [[String: Any]]   // system_profiler -json, array
// func registry(_ arguments: [String]) -> [[String: Any]]  // ioreg -a + arguments
