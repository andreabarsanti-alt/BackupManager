import Foundation
import IOKit

/// What macOS reports about one physical disk and the volumes mounted from it, at one moment.
/// Read from diskutil and the IORegistry only; no file on the drive is opened.
struct DiskSnapshot: Encodable {
    var device: String                 // whole disk, e.g. "disk4" (changes between connections)
    // The disk's own identity. USB enclosures usually answer with their own name instead; then these
    // stay empty (unless SMART gets through) and the enclosure's answers go in `enclosure`.
    var model: String?
    var vendor: String?
    var firmware: String?
    var serial: String?
    var identitySource: String?        // "disk", "smart" or nil (not reported)
    var enclosure: Enclosure?          // USB enclosure / bridge, when connected by USB
    var sizeBytes: Int64
    var blockSize: Int?
    var solidState: Bool?
    var mediumType: String?            // "Rotational" / "Solid State", when reported
    var partitionScheme: String?
    var isInternal: Bool
    var busProtocol: String?
    var smartStatus: String?
    var io: IOStats?                   // error/retry counters kept by macOS since the disk was connected
    var connection: ConnectionInfo?
    var volumes: [VolumeSnapshot]
}

/// Counters macOS keeps per disk since it was connected (IOBlockStorageDriver "Statistics"; times in ns).
struct IOStats: Codable {
    var readErrors: Int64
    var writeErrors: Int64
    var readRetries: Int64
    var writeRetries: Int64
    var bytesRead: Int64
    var bytesWritten: Int64
    var readOps: Int64?
    var writeOps: Int64?
    var readTimeNs: Int64?         // total time spent reading
    var readLatencyNs: Int64?      // total latency (time to first byte) of reads
    /// Average time per read operation, in milliseconds.
    var readMsPerOp: Double? {
        guard let ops = readOps, ops > 0, let t = readTimeNs else { return nil }
        return Double(t) / Double(ops) / 1e6
    }
}

struct Enclosure: Codable, Equatable {
    var vendor: String?
    var product: String?
    var serial: String?
    var serialText: String?            // serial decoded when the enclosure reports it as hex text (WD does)
    var firmware: String?
}

struct VolumeSnapshot: Encodable {
    var uuid: String
    var name: String
    var mount: String
    var device: String                 // e.g. "disk4s2"
    var filesystem: String?            // e.g. "Journaled HFS+", "APFS", "ExFAT"
    var filesystemType: String?        // e.g. "hfs", "apfs", "exfat"
    var caseSensitive: Bool
    var journaled: Bool?
    var encrypted: Bool?
    var apfsContainer: String?
    var mountedAt: String?             // when the mount point appeared (start of this connection)
    var totalBytes: Int64
    var usedBytes: Int64
    var freeBytes: Int64
}

enum Hardware {
    /// External disks with at least one volume mounted under /Volumes.
    /// Connected disks, remembered for 20 s (asking macOS about a busy drive is slow and adds load).
    /// `fresh` asks again now; plugging in or ejecting a drive clears the memory (`invalidate`).
    static func connected(fresh: Bool = false) -> [DiskSnapshot] {
        cacheLock.lock()
        if !fresh, let c = cache, Date().timeIntervalSince(c.at) < 20 { cacheLock.unlock(); return c.disks }
        let asked = generation
        cacheLock.unlock()
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        let mounts = urls.map(\.path).filter { $0.hasPrefix("/Volumes/") }
        let found = mounts.compactMap { m -> Found? in
            if let v = volume(m) { cacheLock.lock(); lastVolume[m] = v; cacheLock.unlock(); return v }
            // macOS did not answer in time, but the volume is still mounted: use what we knew a moment ago.
            cacheLock.lock(); defer { cacheLock.unlock() }; return lastVolume[m]
        }
        let all = group(found), disks = all.filter { !$0.isInternal }
        cacheLock.lock()
        // A drive came or went while we were asking: this answer may already be out of date, so don't remember it.
        if asked == generation {
            cache = (Date(), disks)
            recognized = Set(all.flatMap { $0.volumes.map(\.mount) })
        }
        lastVolume = lastVolume.filter { mounts.contains($0.key) }
        cacheLock.unlock()
        return disks
    }

    static func invalidate() { cacheLock.lock(); cache = nil; generation += 1; cacheLock.unlock() }

    /// Wait (at most `timeout` seconds) until a volume that was unmounted for a check is mounted and answering again.
    static func waitForVolume(_ uuid: String, timeout: Double) {
        let end = Date().addingTimeInterval(timeout)
        while true {
            invalidate()
            if connected(fresh: true).contains(where: { $0.volumes.contains { $0.uuid == uuid } }) || Date() >= end { return }
            Thread.sleep(forTimeInterval: 1)
        }
    }

    /// Safety net for drives the mount notifications miss, or that macOS did not describe in time when they were
    /// plugged in. Every 5 s compares the kernel's mount table with the volumes recognized; if they differ, asks
    /// again (less and less often, up to once a minute, while a drive does not answer). Calls `changed` when the
    /// connected volumes are not those last given to the page (`shown`).
    static func watch(_ changed: @escaping () -> Void) {
        Thread.detachNewThread {
            var before = Set<String>(), wait = 5.0, next = Date.distantPast
            while true {
                Thread.sleep(forTimeInterval: 5)
                autoreleasepool {
                    guard let table = mountTable() else { return }
                    let mounts = Set(table.filter { $0.mount.hasPrefix("/Volumes/") && $0.flags & UInt32(MNT_LOCAL) != 0 && $0.flags & UInt32(MNT_DONTBROWSE) == 0 }.map(\.mount))
                    if mounts != before { before = mounts; wait = 5; next = .distantPast }
                    cacheLock.lock(); let same = mounts == recognized; cacheLock.unlock()
                    if same { wait = 5; next = .distantPast }
                    else if Date() >= next {
                        invalidate()
                        _ = connected(fresh: true)
                        next = Date().addingTimeInterval(wait); wait = min(wait * 2, 60)
                    }
                    cacheLock.lock()
                    let stale = shownVolumes != nil && cache != nil && shownVolumes != volumeIds(cache!.disks)
                    cacheLock.unlock()
                    if stale { changed() }
                }
            }
        }
    }

    /// The page has been given these disks.
    static func shown(_ disks: [DiskSnapshot]) { cacheLock.lock(); shownVolumes = volumeIds(disks); cacheLock.unlock() }

    private static func volumeIds(_ disks: [DiskSnapshot]) -> Set<String> {
        Set(disks.flatMap { d in d.volumes.map { "\(d.device) \($0.uuid) \($0.mount)" } })
    }

    private static var recognized = Set<String>()     // mount points described in the last answer, internal disks included
    private static var shownVolumes: Set<String>?
    private static var cache: (at: Date, disks: [DiskSnapshot])?
    private static var generation = 0   // goes up at each invalidate
    private static var lastVolume: [String: Found] = [:]
    private static var lastPhysical: [String: DiskSnapshot] = [:]
    private static let cacheLock = NSLock()

    /// The disk holding `mount` (any mount point, including internal ones — used for testing).
    static func disk(at mount: String) -> DiskSnapshot? {
        guard let v = volume(mount) else { return nil }
        let siblings = connected().first { $0.device == v.whole }?.volumes ?? []
        return group([v]).first.map { d in
            var d = d
            d.volumes += siblings.filter { $0.uuid != v.snapshot.uuid }
            return d
        }
    }

    // MARK: -

    private typealias Found = (whole: String, snapshot: VolumeSnapshot)

    private static func volume(_ mount: String) -> Found? {
        guard let p = diskutilInfo(mount), let dev = p["DeviceIdentifier"] as? String,
              let uuid = (p["VolumeUUID"] as? String) ?? (p["DiskUUID"] as? String) else { return nil }
        // APFS volumes sit on a synthesized container disk; the physical disk is behind its physical store.
        var whole = (p["ParentWholeDisk"] as? String) ?? dev
        if let stores = p["APFSPhysicalStores"] as? [[String: Any]], let store = stores.first?["APFSPhysicalStore"] as? String {
            // If the store does not answer, give up on this volume for now (the caller reuses the last answer)
            // rather than report the container disk, whose smaller size would look like the drive changed size.
            guard let sp = diskutilInfo(store), let w = sp["ParentWholeDisk"] as? String else { return nil }
            whole = w
        }
        let fs = try? FileManager.default.attributesOfFileSystem(forPath: mount)
        var total = (fs?[.systemSize] as? NSNumber)?.int64Value ?? 0
        let free = (fs?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        // Volumes sharing an APFS container: macOS gives the container's size, and total − free counts the other
        // volumes' data too. Take what this volume holds, and as its size the most it can grow to.
        if let c = p["APFSContainerReference"] as? String, sharesContainer(c), let own = Space.used(mount) { total = own + free }
        let fsName = (p["FilesystemName"] as? String) ?? (p["FilesystemUserVisibleName"] as? String)
        let fsType = p["FilesystemType"] as? String
        let journaled: Bool? = fsType == "hfs" ? (fsName ?? "").contains("Journaled") : nil
        let encrypted = (p["Encryption"] as? Bool) ?? (p["FileVault"] as? Bool)
        return (whole, VolumeSnapshot(
            uuid: uuid, name: (p["VolumeName"] as? String) ?? (mount as NSString).lastPathComponent, mount: mount, device: dev,
            filesystem: fsName, filesystemType: fsType,
            caseSensitive: (fsName ?? "").localizedCaseInsensitiveContains("case-sensitive"),
            journaled: journaled, encrypted: encrypted, apfsContainer: p["APFSContainerReference"] as? String,
            mountedAt: ((try? FileManager.default.attributesOfItem(atPath: mount))?[.creationDate] as? Date).map(isoString),
            totalBytes: total, usedBytes: total - free, freeBytes: free))
    }

    /// Whether an APFS container (e.g. "disk5") has more than one volume, mounted or not (disk5s1, disk5s2; disk5s1s1 is a snapshot).
    private static func sharesContainer(_ container: String) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        return names.filter { $0.hasPrefix(container + "s") && Int($0.dropFirst(container.count + 1)) != nil }.count > 1
    }

    private static func group(_ vols: [Found]) -> [DiskSnapshot] {
        var order: [String] = []
        var byDisk: [String: [VolumeSnapshot]] = [:]
        for v in vols {
            if byDisk[v.whole] == nil { order.append(v.whole) }
            byDisk[v.whole, default: []].append(v.snapshot)
        }
        return order.compactMap { whole in
            // Same for the physical disk: a slow answer reuses the last one.
            var phys = physical(whole)
            cacheLock.lock()
            if let p = phys { lastPhysical[whole] = p } else { phys = lastPhysical[whole] }
            cacheLock.unlock()
            guard var d = phys else { return nil }
            d.volumes = byDisk[whole]!.sorted { $0.name < $1.name }
            return d
        }
    }

    private static func physical(_ whole: String) -> DiskSnapshot? {
        guard let p = diskutilInfo(whole) else { return nil }
        var chars: [String: Any]?
        var usb: io_registry_entry_t = 0
        var stats: [String: Any]?
        walkRegistry(bsdName: whole) { entry in
            if stats == nil, let st: [String: Any] = registryProperty(entry, "Statistics") { stats = st }
            if chars == nil, let c: [String: Any] = registryProperty(entry, "Device Characteristics") { chars = c }
            if usb == 0, IOObjectConformsTo(entry, "IOUSBHostDevice") != 0 { IOObjectRetain(entry); usb = entry }
        }
        var enclosure: Enclosure?
        if usb != 0 {
            let serial = clean(registryProperty(usb, "USB Serial Number") ?? registryProperty(usb, "kUSBSerialNumberString"))
            enclosure = Enclosure(vendor: registryProperty(usb, "USB Vendor Name") ?? registryProperty(usb, "kUSBVendorString"),
                                  product: registryProperty(usb, "USB Product Name") ?? registryProperty(usb, "kUSBProductString"),
                                  serial: serial, serialText: serial.flatMap(hexText))
            IOObjectRelease(usb)
        }
        func n(_ k: String) -> Int64 { (stats?[k] as? NSNumber)?.int64Value ?? 0 }
        let io = stats.map { _ in IOStats(readErrors: n("Errors (Read)"), writeErrors: n("Errors (Write)"),
                                          readRetries: n("Retries (Read)"), writeRetries: n("Retries (Write)"),
                                          bytesRead: n("Bytes (Read)"), bytesWritten: n("Bytes (Write)"),
                                          readOps: n("Operations (Read)"), writeOps: n("Operations (Write)"),
                                          readTimeNs: n("Total Time (Read)"), readLatencyNs: n("Latency Time (Read)")) }
        func c(_ k: String) -> String? { clean(chars?[k] as? String) }
        // Through a USB bridge, "Device Characteristics" often describe the bridge: when the product name or
        // serial is the enclosure's own, keep them as enclosure facts, not as the disk's identity.
        var model = c("Product Name") ?? clean(p["MediaName"] as? String)
        var vendor = c("Vendor Name"), firmware = c("Product Revision Level"), serial = c("Serial Number")
        func same(_ a: String?, _ b: String?) -> Bool { a != nil && b != nil && a!.caseInsensitiveCompare(b!) == .orderedSame }
        if let e = enclosure, same(model, e.product) || same(serial, e.serial) {
            enclosure?.firmware = firmware
            model = nil; vendor = nil; firmware = nil
            if same(serial, e.serial) { serial = nil }
        }
        return DiskSnapshot(
            device: whole,
            model: model, vendor: vendor, firmware: firmware, serial: serial,
            identitySource: model != nil || serial != nil ? "disk" : nil,
            enclosure: enclosure,
            sizeBytes: (p["Size"] as? NSNumber)?.int64Value ?? (p["TotalSize"] as? NSNumber)?.int64Value ?? 0,
            blockSize: p["DeviceBlockSize"] as? Int, solidState: p["SolidState"] as? Bool, mediumType: c("Medium Type"),
            partitionScheme: clean(p["Content"] as? String), isInternal: (p["Internal"] as? Bool) ?? false,
            busProtocol: p["BusProtocol"] as? String, smartStatus: p["SMARTStatus"] as? String, io: io,
            connection: Connection.info(bsdName: whole), volumes: [])
    }

    /// "5758443245323041554B5658" → "WXD2E20AUKVX" when a serial is printable ASCII written in hex.
    static func hexText(_ s: String) -> String? {
        guard s.count >= 8, s.count % 2 == 0, s.allSatisfy(\.isHexDigit) else { return nil }
        var bytes: [UInt8] = []
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            guard let b = UInt8(s[i..<j], radix: 16), (0x21...0x7E).contains(b) else { return nil }
            bytes.append(b); i = j
        }
        let t = String(decoding: bytes, as: UTF8.self)
        return t.contains(where: \.isLetter) ? t : nil
    }

    /// Trim, and drop empty or placeholder values (some enclosures report "000000000000").
    private static func clean(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty,
              t.contains(where: { $0 != "0" }) else { return nil }
        return t
    }
}
