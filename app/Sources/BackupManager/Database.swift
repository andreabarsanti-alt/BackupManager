import Foundation

/// The database: plain text files under `data/`, kept in git.
///
///   data/disks.json                 one record per physical disk (hardware identity + your notes)
///   data/volumes.json               one record per volume, by volume UUID, with the disk it lives on
///   data/readings/<disk id>.jsonl   one line per reading: space, SMART, I/O counters, log, connection, changes
///   data/checks/<disk id>.jsonl     one line per check you started: filesystem check, speed test, surface read
///
/// JSON is written with sorted keys so git diffs show exactly what changed. Readings are
/// append-only. Future file lists and checksums will go in their own files under data/.

struct DiskRecord: Codable {
    var id: String
    // Entered by the user
    var label: String                  // the disk's own label (e.g. what is written on it); first set from its volume names
    var location: String?
    var purchaseDate: String?
    var notes: String?
    var symptoms: [Symptom]?           // things you noticed: clicking, slow to mount, disconnects
    // Read from the hardware (updated if it changes)
    var model: String?
    var vendor: String?
    var firmware: String?
    var serial: String?
    var identitySource: String?        // "disk", "smart" or nil: model/serial not reported (USB enclosure)
    var enclosure: Enclosure?
    var sizeBytes: Int64
    var blockSize: Int?
    var solidState: Bool?
    var mediumType: String?
    var partitionScheme: String?
    var firstSeen: String
    var lastRead: String
}

struct Symptom: Codable {
    var date: String
    var text: String
}

struct VolumeRecord: Codable {
    var uuid: String
    var diskId: String
    var name: String
    var filesystem: String?
    var filesystemType: String?
    var caseSensitive: Bool
    var journaled: Bool?
    var encrypted: Bool?
    var sizeBytes: Int64
    var firstSeen: String
    var lastRead: String
    var obsolete: String?            // when the user marked it as gone (reformatted or replaced); a new reading of it clears this
}

struct Reading: Codable {
    struct Volume: Codable {
        var uuid: String
        var name: String
        var mount: String
        var device: String
        var mountedAt: String?
        var totalBytes: Int64
        var usedBytes: Int64
        var freeBytes: Int64
    }
    var readAt: String
    var device: String
    var busProtocol: String?
    var smartStatus: String?
    var io: IOStats?
    var smart: SmartDetails?
    var log: LogSummary?
    var connection: ConnectionInfo?
    var changes: [String]?           // hardware or volume changes since the previous reading
    var volumes: [Volume]
    var after: String?              // made by itself right after this check (fsck, speed, surface, checksum): its time per read is the check's
}

final class Database {
    let root: URL                     // the repository folder; data lives in root/data
    let lock: DataLock                // one writer at a time, also across accounts
    var dir: URL { root.appendingPathComponent("data") }
    private var disksFile: URL { dir.appendingPathComponent("disks.json") }
    private var volumesFile: URL { dir.appendingPathComponent("volumes.json") }
    private func readingsFile(_ id: String) -> URL { dir.appendingPathComponent("readings/\(id).jsonl") }
    private func checksFile(_ id: String) -> URL { dir.appendingPathComponent("checks/\(id).jsonl") }

    init(root: URL) { self.root = root; lock = DataLock.of(root) }

    func disks() -> [String: DiskRecord] {
        // Records written before "name" became "label" are read as label.
        guard let raw = try? Data(contentsOf: disksFile),
              var all = try? JSONSerialization.jsonObject(with: raw) as? [String: [String: Any]] else { return [:] }
        for (k, var v) in all where v["label"] == nil { v["label"] = v.removeValue(forKey: "name"); all[k] = v }
        guard let fixed = try? JSONSerialization.data(withJSONObject: all) else { return [:] }
        return (try? JSON.decoder.decode([String: DiskRecord].self, from: fixed)) ?? [:]
    }
    func volumes() -> [String: VolumeRecord] { load(volumesFile) ?? [:] }
    /// The volumes that still exist: their files count as copies. Obsolete ones are kept only as history.
    func activeVolumes() -> [String: VolumeRecord] { volumes().filter { $0.value.obsolete == nil } }

    /// Mark a volume that no longer exists (reformatted or replaced), or undo it. A copy leaves its backup; the one other
    /// volume of the drive that is in no backup, if there is exactly one, takes its place.
    func setObsolete(_ uuid: String, _ on: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        var vols = volumes()
        guard let v = vols[uuid] else { throw AppError("Unknown volume.") }
        if on {
            if readings(v.diskId).last?.volumes.contains(where: { $0.uuid == uuid }) == true {
                throw AppError("\(v.name) was on the drive at its last reading: it is not obsolete. If you just reformatted the drive, press Read first.")
            }
            let all = backups()
            if all[uuid] != nil { throw AppError("\(v.name) is the primary of a backup: change its backup role first.") }
            if let b = all.values.first(where: { $0.copies.contains(uuid) }) {
                let used = Set(all.values.flatMap { [$0.primary] + $0.copies })
                let next = vols.values.filter { $0.diskId == v.diskId && $0.uuid != uuid && $0.obsolete == nil && !used.contains($0.uuid) }
                try setRole(uuid, role: "none", backup: nil)
                if next.count == 1 { try setRole(next[0].uuid, role: "copy", backup: b.id) }
            }
        }
        vols[uuid]?.obsolete = on ? isoNow() : nil
        try save(vols, volumesFile)
    }

    /// Remove an obsolete volume from the record for good: its entry, file list, scans and checksums. The drive's readings and
    /// checks stay: damage found on the volume still says something about the drive. Git history keeps the rest.
    func removeVolume(_ uuid: String) throws {
        lock.lock(); defer { lock.unlock() }
        var vols = volumes()
        guard let v = vols[uuid] else { throw AppError("Unknown volume.") }
        guard v.obsolete != nil else { throw AppError("\(v.name) is not marked obsolete: only obsolete volumes can be removed.") }
        guard !backups().values.contains(where: { $0.primary == uuid || $0.copies.contains(uuid) }) else { throw AppError("\(v.name) is part of a backup: change its backup role first.") }
        vols[uuid] = nil
        try save(vols, volumesFile)
        forgetContent(uuid); forgetChecksums(uuid)
    }

    func readings(_ id: String) -> [Reading] { lines(readingsFile(id)) }
    func checks(_ id: String) -> [Check] { lines(checksFile(id)) }

    func addCheck(_ id: String, _ c: Check) throws {
        lock.lock(); defer { lock.unlock() }
        try append(c, checksFile(id))
    }

    private func lines<T: Decodable>(_ url: URL) -> [T] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSON.decoder.decode(T.self, from: Data($0.utf8)) }
    }

    /// Which recorded disk a snapshot is: same disk serial, else one of its volume UUIDs,
    /// else (no disk serial on either side) the same enclosure serial.
    func match(_ s: DiskSnapshot, disks: [String: DiskRecord], volumes: [String: VolumeRecord]) -> String? {
        if let sn = s.serial, let d = disks.values.first(where: { $0.serial == sn }) { return d.id }
        for v in s.volumes { if let id = volumes[v.uuid]?.diskId, disks[id] != nil { return id } }
        if s.serial == nil, let es = s.enclosure?.serial,
           let d = disks.values.first(where: { $0.serial == nil && $0.enclosure?.serial == es && $0.sizeBytes == s.sizeBytes }) { return d.id }
        return nil
    }

    /// Record a reading of a connected disk: create or update its disk and volume records and
    /// append one line to its readings. Returns the disk id.
    @discardableResult
    func record(_ s0: DiskSnapshot, smart: SmartDetails? = nil, log: LogSummary? = nil, after: String? = nil) throws -> String {
        lock.lock(); defer { lock.unlock() }
        var s = s0
        // SMART reports the disk's own identity even when the USB bridge hides it.
        if s.identitySource == nil, let sm = smart, sm.available, sm.model != nil || sm.serial != nil {
            s.model = sm.model; s.serial = sm.serial; s.firmware = sm.firmware; s.vendor = nil; s.identitySource = "smart"
        }
        var disks = disks(), vols = volumes()
        let now = isoNow()
        let known = match(s, disks: disks, volumes: vols)
        let id = known ?? newId(s, taken: disks)
        let label = s.volumes.map(\.name).joined(separator: " · ")
        var d = disks[id] ?? DiskRecord(id: id, label: label.isEmpty ? id : label, sizeBytes: s.sizeBytes, firstSeen: now, lastRead: now)
        let changes = known == nil ? [] : self.changes(d, s, vols.values.filter { $0.diskId == id && $0.obsolete == nil })
        if s.identitySource != nil {
            d.model = s.model; d.vendor = s.vendor; d.firmware = s.firmware; d.serial = s.serial
            d.identitySource = s.identitySource
        } else if d.identitySource == nil {
            // Not reported: clear values an earlier version took from the enclosure.
            d.model = nil; d.vendor = nil; d.firmware = nil
            if d.serial == s.enclosure?.serial { d.serial = nil }
        }
        d.enclosure = s.enclosure; d.sizeBytes = s.sizeBytes; d.blockSize = s.blockSize
        d.solidState = s.solidState; d.mediumType = s.mediumType; d.partitionScheme = s.partitionScheme
        d.lastRead = now
        disks[id] = d
        for v in s.volumes {
            vols[v.uuid] = VolumeRecord(uuid: v.uuid, diskId: id, name: v.name, filesystem: v.filesystem,
                                        filesystemType: v.filesystemType, caseSensitive: v.caseSensitive,
                                        journaled: v.journaled, encrypted: v.encrypted, sizeBytes: v.totalBytes,
                                        firstSeen: vols[v.uuid]?.firstSeen ?? now, lastRead: now)
        }
        let r = Reading(readAt: now, device: s.device, busProtocol: s.busProtocol, smartStatus: s.smartStatus,
                        io: s.io, smart: smart, log: log, connection: s.connection, changes: changes.isEmpty ? nil : changes,
                        volumes: s.volumes.map { .init(uuid: $0.uuid, name: $0.name, mount: $0.mount, device: $0.device, mountedAt: $0.mountedAt,
                                                       totalBytes: $0.totalBytes, usedBytes: $0.usedBytes, freeBytes: $0.freeBytes) }, after: after)
        try save(disks, disksFile)
        try save(vols, volumesFile)
        try append(r, readingsFile(id))
        return id
    }

    /// Save the fields the user types in.
    func edit(_ id: String, label: String?, location: String?, purchaseDate: String?, notes: String?) throws {
        lock.lock(); defer { lock.unlock() }
        var disks = disks()
        guard var d = disks[id] else { throw AppError("Unknown drive \(id).") }
        if let l = label?.trimmingCharacters(in: .whitespacesAndNewlines), !l.isEmpty { d.label = l }
        func opt(_ s: String?) -> String? { s.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } }
        if let location { d.location = opt(location) }
        if let purchaseDate { d.purchaseDate = opt(purchaseDate) }
        if let notes { d.notes = opt(notes) }
        disks[id] = d
        try save(disks, disksFile)
    }

    /// Hardware or volume differences between the record and what is connected now.
    private func changes(_ d: DiskRecord, _ s: DiskSnapshot, _ oldVols: [VolumeRecord]) -> [String] {
        var out: [String] = []
        func diff(_ what: String, _ a: String?, _ b: String?) {
            if let a, let b, a != b { out.append("\(what) changed: \(a) → \(b)") }
        }
        if d.sizeBytes != s.sizeBytes { out.append("Size changed: \(d.sizeBytes) → \(s.sizeBytes) bytes") }
        if d.identitySource != nil && s.identitySource != nil {
            diff("Disk serial", d.serial, s.serial); diff("Model", d.model, s.model); diff("Firmware", d.firmware, s.firmware)
        }
        diff("Enclosure", d.enclosure?.product, s.enclosure?.product)
        diff("Enclosure serial", d.enclosure?.serial, s.enclosure?.serial)
        let nowIds = Set(s.volumes.map(\.uuid))
        let newVols = s.volumes.filter { v in !oldVols.contains { $0.uuid == v.uuid } }
        for o in oldVols where !nowIds.contains(o.uuid) {
            if newVols.contains(where: { $0.name == o.name }) { out.append("Volume \(o.name) has a new volume ID: reformatted or replaced") }
            else { out.append("Volume \(o.name) not mounted") }
        }
        for v in newVols where !oldVols.contains(where: { $0.name == v.name }) { out.append("New volume \(v.name)") }
        return out
    }

    func addSymptom(_ id: String, date: String, text: String) throws {
        lock.lock(); defer { lock.unlock() }
        var disks = disks()
        guard var d = disks[id] else { throw AppError("Unknown drive \(id).") }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { throw AppError("Describe what you noticed.") }
        d.symptoms = ((d.symptoms ?? []) + [Symptom(date: date.isEmpty ? String(isoNow().prefix(10)) : date, text: t)])
            .sorted { $0.date < $1.date }
        disks[id] = d
        try save(disks, disksFile)
    }

    func removeSymptom(_ id: String, index: Int) throws {
        lock.lock(); defer { lock.unlock() }
        var disks = disks()
        guard var d = disks[id], var list = d.symptoms, list.indices.contains(index) else { throw AppError("Nothing to remove.") }
        list.remove(at: index)
        d.symptoms = list.isEmpty ? nil : list
        disks[id] = d
        try save(disks, disksFile)
    }

    /// Forget a disk: its record, its volumes and its readings.
    func forget(_ id: String) throws {
        lock.lock(); defer { lock.unlock() }
        var disks = disks(), vols = volumes()
        guard disks.removeValue(forKey: id) != nil else { throw AppError("Unknown drive \(id).") }
        for (uuid, v) in vols where v.diskId == id { forgetContent(uuid); forgetChecksums(uuid) }
        vols = vols.filter { $0.value.diskId != id }
        try save(disks, disksFile)
        try save(vols, volumesFile)
        try? FileManager.default.removeItem(at: readingsFile(id))
        try? FileManager.default.removeItem(at: checksFile(id))
    }

    // MARK: -

    /// Readable, file-name-safe id fixed at first sight: disk serial, else enclosure serial, else first volume UUID.
    private func newId(_ s: DiskSnapshot, taken: [String: DiskRecord]) -> String {
        let base: String
        if let sn = s.serial { base = "SN-" + sn }
        else if let es = s.enclosure?.serial { base = "USB-" + es }
        else { base = "VOL-" + (s.volumes.first?.uuid ?? UUID().uuidString) }
        let safe = String(base.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        var id = safe, n = 2
        while taken[id] != nil { id = "\(safe)-\(n)"; n += 1 }
        return id
    }

    private func load<T: Decodable>(_ url: URL) -> T? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? JSON.decoder.decode(T.self, from: d)
    }

    private func save<T: Encodable>(_ v: T, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var d = try JSON.encoder().encode(v)
        d.append(0x0A)
        try d.write(to: url, options: .atomic)
    }

    private func append<T: Encodable>(_ v: T, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var line = try JSON.encoder(pretty: false).encode(v)
        line.append(0x0A)
        try appendLine(line, to: url)
    }
}
