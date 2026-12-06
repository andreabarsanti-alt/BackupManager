import Foundation
import IOKit

/// How a drive is connected to the Mac, read from the macOS hardware registry (not from the drive):
/// walks from the disk's storage object up to the USB controller and records every USB device
/// on the way — the drive's own enclosure first, then any hubs — with its link speed.
struct ConnectionHop: Codable {
    var name: String
    var vendor: String?
    var isHub: Bool
    var linkBps: Int64?
    var usbVersion: String?        // USB version the device supports (bcdUSB), e.g. "3.1"
}

struct ConnectionInfo: Codable {
    var linkBps: Int64?            // the drive enclosure's own link
    var hubs: Int                  // hubs between the drive and the Mac
    var hops: [ConnectionHop]      // drive enclosure first, then towards the Mac
    var summary: String            // e.g. "USB 2 (480 Mbit/s) via 1 hub (VIA Labs USB2.0 Hub)"
    var belowCapability: Bool?     // the enclosure supports USB 3 but is linked slower (cable, port or hub)

    static func speedName(_ bps: Int64?) -> String {
        guard let b = bps else { return "unknown speed" }
        switch b {
        case ..<13_000_000: return "USB 1 (\(b / 1_000_000) Mbit/s)"
        case ..<1_000_000_000: return "USB 2 (\(b / 1_000_000) Mbit/s)"
        case ..<6_000_000_000: return "USB 3 (5 Gbit/s)"
        case ..<11_000_000_000: return "USB 3.2 (10 Gbit/s)"
        default: return "\(b / 1_000_000_000) Gbit/s"
        }
    }
}

/// Walk the IORegistry from a BSD device (e.g. "disk4") towards the root, calling `visit` on each entry.
func walkRegistry(bsdName: String, _ visit: (io_registry_entry_t) -> Void) {
    let name = bsdName.hasPrefix("/dev/") ? String(bsdName.dropFirst(5)) : bsdName
    guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, name) else { return }
    var entry = IOServiceGetMatchingService(kIOMainPortDefault, matching)
    var depth = 0
    while entry != 0 && depth < 64 {
        depth += 1
        visit(entry)
        var parent: io_registry_entry_t = 0
        let kr = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
        IOObjectRelease(entry)
        entry = kr == KERN_SUCCESS ? parent : 0
    }
    if entry != 0 { IOObjectRelease(entry) }
}

func registryProperty<T>(_ entry: io_registry_entry_t, _ key: String) -> T? {
    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? T
}

enum Connection {
    static func info(bsdName: String) -> ConnectionInfo? {
        var hops: [ConnectionHop] = []
        walkRegistry(bsdName: bsdName) { entry in
            guard IOObjectConformsTo(entry, "IOUSBHostDevice") != 0 else { return }
            let cls: NSNumber? = registryProperty(entry, "bDeviceClass")
            let speed: NSNumber? = registryProperty(entry, "UsbLinkSpeed")
            let bcd: NSNumber? = registryProperty(entry, "bcdUSB")
            hops.append(ConnectionHop(name: registryProperty(entry, "USB Product Name") ?? registryProperty(entry, "kUSBProductString") ?? "USB device",
                                      vendor: registryProperty(entry, "USB Vendor Name"), isHub: cls?.intValue == 9,
                                      linkBps: speed?.int64Value,
                                      usbVersion: bcd.map { String(format: "%x.%x", $0.intValue >> 8, ($0.intValue >> 4) & 0xF) }))
        }
        guard let drive = hops.first else { return nil }
        let hubs = hops.dropFirst().filter(\.isHub)
        let slowest = hops.compactMap(\.linkBps).min()
        var summary = ConnectionInfo.speedName(drive.linkBps)
        summary += hubs.isEmpty ? ", direct" : " via \(hubs.count) hub\(hubs.count == 1 ? "" : "s") (\(hubs.map { [$0.vendor, $0.name].compactMap { $0 }.joined(separator: " ") }.joined(separator: " → ")))"
        if let s = slowest, let d = drive.linkBps, s < d { summary += "; slowest link \(ConnectionInfo.speedName(s))" }
        var below: Bool?
        if let v = drive.usbVersion, let major = Int(v.prefix(1)), let link = drive.linkBps { below = major >= 3 && link < 5_000_000_000 }
        if below == true { summary += "; enclosure supports USB \(drive.usbVersion!)" }
        return ConnectionInfo(linkBps: drive.linkBps, hubs: hubs.count, hops: hops, summary: summary, belowCapability: below)
    }
}
