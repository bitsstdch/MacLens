// SPDX-FileCopyrightText: 2026 bitsstdch
// SPDX-License-Identifier: Apache-2.0

import Foundation
import IOKit

struct TBPCIRecord {
    let uid: UInt64?
    let switchID: UInt64?
    let kind: Kind
    var disks: [TBPCIDisk] = []
    enum Kind { case bridge, endpoint, nvme }
}

private enum PCIRegistry {
    // Only a missing association allows inheritance. A local root, unresolved
    // port, or disagreement ends the search before it reaches another router.
    enum Owner: Equatable {
        case inherit, blocked
        case remote(UInt64?, UInt64?)
    }

    static func number(_ raw: Any?) -> UInt64? {
        if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.uint64Value }
        if let bytes = raw as? Data, (1...8).contains(bytes.count) {
            return bytes.reversed().reduce(0) { ($0 << 8) | UInt64($1) }
        }
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return s.lowercased().hasPrefix("0x") ? UInt64(s.dropFirst(2), radix: 16) : UInt64(s)
    }

    static func identifier(_ raw: Any?) -> UInt64? {
        if let bytes = raw as? Data, bytes.count != 8 { return nil }
        guard let n = number(raw), n != 0, n != .max else { return nil }
        return n
    }

    static func kind(_ raw: Any?) -> TBPCIRecord.Kind? {
        guard let code = number(raw), code > 0, code < 0xFFFFFF else { return nil }
        if code >> 16 == 0x06 { return .bridge }
        // NVMe PCI class identifies a controller, not mounted media or a USB enclosure.
        return code == 0x010802 ? .nvme : .endpoint
    }

    static func owner(guid: Any?, entry: Any?, path: Any?, reverse: Set<UInt64>,
                      resolvePath: (String) -> UInt64?, router: (UInt64) -> Owner) -> Owner {
        let uid = identifier(guid)
        var ports = reverse
        if let entry {
            guard let id = identifier(entry) else { return .blocked }
            ports.insert(id)
        }
        if let path {
            guard let s = path as? String, s.hasPrefix("IOService:/"), let id = resolvePath(s) else { return .blocked }
            ports.insert(id)
        }
        if ports.isEmpty {
            if let uid { return .remote(uid, nil) }
            return guid == nil ? .inherit : .blocked
        }
        guard ports.count == 1, let port = ports.first,
              case let .remote(found, id) = router(port) else { return .blocked }
        if let found, let uid, uid != found { return .blocked }
        return .remote(found ?? uid, id)
    }

    // The caller keeps its reference. Every parent returned by IOKit is owned.
    static func walk(_ start: io_object_t, visit: (io_object_t) -> Owner) -> Owner {
        guard start != 0, IOObjectRetain(start) == KERN_SUCCESS else { return .blocked }
        var current = start
        defer { IOObjectRelease(current) }
        for _ in 0..<64 {
            let result = visit(current)
            if result != .inherit { return result }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS, parent != 0 else { break }
            IOObjectRelease(current)
            current = parent
        }
        return .blocked
    }

    static func property(_ entry: io_object_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, nil, 0)?.takeRetainedValue()
    }

    static func id(_ entry: io_object_t) -> UInt64? {
        var value: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(entry, &value) == KERN_SUCCESS else { return nil }
        return identifier(value)
    }

    static func pathID(_ path: String) -> UInt64? {
        let node = IORegistryEntryFromPath(0, path)
        guard node != 0 else { return nil }
        defer { IOObjectRelease(node) }
        return id(node)
    }

    static func router(_ port: UInt64) -> Owner {
        let node = IOServiceGetMatchingService(0, IORegistryEntryIDMatching(port))
        guard node != 0 else { return .blocked }
        defer { IOObjectRelease(node) }
        return walk(node) { item in
            guard IOObjectConformsTo(item, "IOThunderboltSwitch") != 0 else { return .inherit }
            // Host bridges also carry a Thunderbolt Path on unused sockets.
            let location = [number(property(item, "Depth")), number(property(item, "Route String"))].compactMap { $0 }
            guard !location.isEmpty, location.allSatisfy({ $0 > 0 && $0 != .max }), let switchID = id(item) else { return .blocked }
            return .remote(identifier(property(item, "UID")), switchID)
        }
    }

    static func each(_ type: String, _ body: (io_object_t) -> Void) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(0, IOServiceMatching(type), &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        while case let item = IOIteratorNext(iterator), item != 0 {
            body(item)
            IOObjectRelease(item)
        }
    }

    static func scan() -> [TBPCIRecord] {
        var reverse = [UInt64: Set<UInt64>]()
        each("IOThunderboltPort") { port in
            if let pci = identifier(property(port, "PCI Entry ID")), let key = id(port) {
                reverse[pci, default: []].insert(key)
            }
        }
        let media = tbPCIPhysicalMedia()
        var records = [TBPCIRecord]()
        each("IOPCIDevice") { device in
            guard let entryID = id(device) else { return }
            let disks = media[entryID] ?? []
            let code = kind(property(device, "class-code"))
            guard code != nil || !disks.isEmpty else { return }
            let type: TBPCIRecord.Kind = disks.contains { $0.nvme } ? .nvme : (code ?? .endpoint)
            var sawTunnel = false
            let result = walk(device) { pci in
                if IOObjectConformsTo(pci, "IOUSBHostDevice") != 0 || IOObjectConformsTo(pci, "IOUSBDevice") != 0 { return .blocked }
                guard IOObjectConformsTo(pci, "IOPCIDevice") != 0 else { return .inherit }
                guard let pciID = id(pci) else { return .blocked }
                if property(pci, "IOPCITunnelled") as? Bool == true { sawTunnel = true }
                return owner(guid: property(pci, "Tunnel Endpoint GUID"),
                             entry: property(pci, "Thunderbolt Entry ID"), path: property(pci, "Thunderbolt Path"),
                             reverse: reverse[pciID] ?? [], resolvePath: pathID, router: router)
            }
            if case let .remote(uid, switchID) = result {
                records.append(TBPCIRecord(uid: uid, switchID: switchID, kind: type, disks: disks))
            } else if sawTunnel && !disks.isEmpty {
                // Retain a confirmed tunneled disk even if the route can't be resolved.
                records.append(TBPCIRecord(uid: nil, switchID: nil, kind: type, disks: disks))
            }
        }
        return records
    }
}

func collectTBPCIRecords() -> [TBPCIRecord] { PCIRegistry.scan() }

#if DIAGNOSTICS
func verifyTBPCIRecords() {
    typealias P = PCIRegistry
    let guid = Data([0x12,0x34,0x56,0x78,0,0,0,0])
    let uid: UInt64 = 0x78563412
    precondition(P.identifier(guid) == uid && P.identifier(Data([1])) == nil)
    precondition(P.identifier(true) == nil && P.identifier(UInt64.max) == nil)
    precondition(P.kind(Data([0,4,6,0])) == .bridge && P.kind(Data([2,8,1,0])) == .nvme)
    precondition(P.kind(0x0c0330) == .endpoint && P.kind(nil) == nil)
    func test(_ guid: Any? = nil, _ entry: Any? = nil, _ path: String? = nil, reverse: Set<UInt64> = []) -> P.Owner {
        P.owner(guid: guid, entry: entry, path: path, reverse: reverse,
                resolvePath: { $0 == "IOService:/test" ? 10 : nil },
                router: { $0 == 10 ? .remote(uid, 22) : .blocked })
    }
    precondition(test() == .inherit && test(guid) == .remote(uid, nil))
    precondition(test(guid, 10, "IOService:/test", reverse: [10]) == .remote(uid, 22))
    precondition(test(reverse: [10]) == .remote(uid, 22))
    precondition(test(reverse: [10,11]) == .blocked && test(nil, 11) == .blocked)
    precondition(test(99, 10) == .blocked && test(guid, 10, "IOService:/removed") == .blocked)
    precondition(test(guid, 11, "IOService:/test") == .blocked)
}
#endif
