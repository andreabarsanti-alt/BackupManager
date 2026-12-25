import Foundation

// MARK: - Backups: a primary volume and its copies (data/backups.json)

struct BackupRecord: Codable {
    var id: String                    // the primary volume's UUID
    var name: String
    var primary: String               // volume UUID
    var copies: [String]              // volume UUIDs
    var created: String
}

extension Database {
    private var backupsFile: URL { dir.appendingPathComponent("backups.json") }

    func backups() -> [String: BackupRecord] {
        (try? Data(contentsOf: backupsFile)).flatMap { try? JSON.decoder.decode([String: BackupRecord].self, from: $0) } ?? [:]
    }

    func saveBackup(name: String, primary: String, copies: [String], replacing old: String?) throws {
        lock.lock(); defer { lock.unlock() }
        var all = backups()
        let vols = volumes()
        guard vols[primary] != nil, copies.allSatisfy({ vols[$0] != nil }) else { throw AppError("Unknown volume.") }
        let cs = copies.filter { $0 != primary }          // may be empty: a primary waiting for its copy
        if let old { all.removeValue(forKey: old) }
        // A volume belongs to one backup only.
        for (k, b) in all where b.primary == primary || cs.contains(b.primary) || !Set(b.copies).isDisjoint(with: cs + [primary]) {
            throw AppError("\(vols[b.primary]?.name ?? k) is already in the backup \"\(b.name)\".")
        }
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        all[primary] = BackupRecord(id: primary, name: n.isEmpty ? (vols[primary]?.name ?? primary) : n, primary: primary, copies: cs,
                                    created: all[primary]?.created ?? isoNow())
        try writeJSON(all, backupsFile)
    }

    /// Set a volume's role: "none", "primary" (its own backup) or "copy" of backup `backup`.
    func setRole(_ uuid: String, role: String, backup: String?) throws {
        lock.lock(); defer { lock.unlock() }
        var all = backups()
        let vols = volumes()
        guard let v = vols[uuid] else { throw AppError("Unknown volume.") }
        if role != "none", v.obsolete != nil { throw AppError("\(v.name) is marked obsolete: it cannot be part of a backup.") }
        // Leave the current role first. A primary taken out of its backup ends that backup (copies become free).
        all.removeValue(forKey: uuid)
        for (k, var b) in all where b.copies.contains(uuid) { b.copies.removeAll { $0 == uuid }; all[k] = b }
        switch role {
        case "primary":
            all[uuid] = BackupRecord(id: uuid, name: v.name, primary: uuid, copies: [], created: isoNow())
        case "copy":
            guard let id = backup, var b = all[id] else { throw AppError("Choose the backup this volume is a copy of.") }
            b.copies.append(uuid); all[id] = b
        default: break
        }
        try writeJSON(all, backupsFile)
    }

    func renameBackup(_ id: String, to name: String) throws {
        lock.lock(); defer { lock.unlock() }
        var all = backups()
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { throw AppError("Enter a name.") }
        guard var b = all[id] else { throw AppError("Unknown backup.") }
        b.name = n; all[id] = b
        try writeJSON(all, backupsFile)
    }

    func deleteBackup(_ id: String) throws {
        lock.lock(); defer { lock.unlock() }
        var all = backups()
        guard all.removeValue(forKey: id) != nil else { throw AppError("Unknown backup.") }
        try writeJSON(all, backupsFile)
    }

    func writeJSON<T: Encodable>(_ v: T, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var d = try JSON.encoder().encode(v); d.append(0x0A)
        try d.write(to: url, options: .atomic)
    }
}

// MARK: - Comparing a primary with a copy

struct DiffFile: Codable {
    var path: String
    var size: Int64
    var mtime: Int64
    var otherPath: String? = nil      // moved: where it is on the copy
    var otherSize: Int64? = nil       // different: the copy's version
    var otherMtime: Int64? = nil
}

struct FolderDiff: Codable {
    var name: String                  // top-level folder ("" = files at the root)
    var identical = Tally(), onlyPrimary = Tally(), onlyCopy = Tally(), different = Tally(), moved = Tally()
}

struct Comparison: Codable {
    var primaryScan: String?
    var copyScan: String?
    var identical = Tally(), onlyPrimary = Tally(), onlyCopy = Tally(), different = Tally(), moved = Tally()
    var folders: [FolderDiff] = []
    var examples: [String: [DiffFile]] = [:]   // only_primary, only_copy, different, moved, content_differs (≤ 1000 each)
    var verified: Tally? = nil        // identical files whose checksums match on both sides
    var contentDiffers: Tally? = nil  // same path, size and date, but different checksums
    var unverified: Tally? = nil      // identical files without a checksum on one side
    var libraries: [LibraryDiff]? = nil     // the primary's libraries, apart from the originals; nil: not measured on both sides
    var librariesUnchecked: [String]? = nil // there are libraries, but these sides' last scan did not measure them (primary, copy)
}

/// With checksums on both volumes: identical files (same path, size, date) are verified by content.
func verifyByChecksum(_ r: inout Comparison, _ p: [FileEntry], _ c: [FileEntry], _ cp: [String: ChecksumEntry], _ cc: [String: ChecksumEntry]) {
    var ok = Tally(), bad = Tally(), none = Tally(), examples: [DiffFile] = []
    let copyFiles = Dictionary(c.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
    for f in p {
        guard let g = copyFiles[f.path], g.size == f.size, g.mtime == f.mtime else { continue }
        guard let a = cp[f.path], a.size == f.size, a.mtime == f.mtime, let b = cc[f.path], b.size == g.size, b.mtime == g.mtime else { none.add(f.size); continue }
        if a.sha256 == b.sha256 { ok.add(f.size) }
        else { bad.add(f.size); if examples.count < 1000 { examples.append(DiffFile(path: f.path, size: f.size, mtime: f.mtime)) } }
    }
    r.verified = ok; r.contentDiffers = bad; r.unverified = none
    r.examples["content_differs"] = examples
}

/// `collect` also receives the complete lists (for FreeFileSync jobs).
func compareVolumes(_ p: [FileEntry], _ c: [FileEntry], collect: ((SyncLists) -> Void)? = nil) -> Comparison {
    var r = Comparison()
    var folders: [String: FolderDiff] = [:]
    func top(_ path: String) -> String { path.contains("/") ? String(path.split(separator: "/")[0]) : "" }
    func bump(_ path: String, _ kp: WritableKeyPath<FolderDiff, Tally>, _ size: Int64) {
        let t = top(path)
        var f = folders[t] ?? FolderDiff(name: t)
        f[keyPath: kp].add(size); folders[t] = f
    }
    var onlyP: [FileEntry] = [], onlyC: [FileEntry] = []
    var different: [DiffFile] = []
    var lists = SyncLists()
    var i = 0, j = 0
    while i < p.count || j < c.count {
        if j >= c.count || (i < p.count && p[i].path.utf8.lexicographicallyPrecedes(c[j].path.utf8)) { onlyP.append(p[i]); i += 1 }
        else if i >= p.count || c[j].path.utf8.lexicographicallyPrecedes(p[i].path.utf8) { onlyC.append(c[j]); j += 1 }
        else {
            if p[i].size == c[j].size && p[i].mtime == c[j].mtime { r.identical.add(p[i].size); bump(p[i].path, \.identical, p[i].size) }
            else {
                r.different.add(p[i].size); bump(p[i].path, \.different, p[i].size)
                if collect != nil { lists.different.append((p[i], c[j])) }
                if different.count < 1000 { different.append(DiffFile(path: p[i].path, size: p[i].size, mtime: p[i].mtime, otherSize: c[j].size, otherMtime: c[j].mtime)) }
            }
            i += 1; j += 1
        }
    }
    // Moved: a file only on one side whose name, size and date match a file only on the other side.
    func key(_ f: FileEntry) -> String { "\(f.path.split(separator: "/").last ?? "")\t\(f.size)\t\(f.mtime)" }
    var copyByKey: [String: [Int]] = [:]
    for (k, f) in onlyC.enumerated() { copyByKey[key(f), default: []].append(k) }
    var usedCopy = Set<Int>()
    var moved: [DiffFile] = []
    var stillP: [FileEntry] = []
    for f in onlyP {
        if var list = copyByKey[key(f)], let k = list.popLast() {
            copyByKey[key(f)] = list; usedCopy.insert(k)
            r.moved.add(f.size); bump(f.path, \.moved, f.size)
            if collect != nil { lists.moved.append((f, onlyC[k].path)) }
            if moved.count < 1000 { moved.append(DiffFile(path: f.path, size: f.size, mtime: f.mtime, otherPath: onlyC[k].path)) }
        } else { stillP.append(f) }
    }
    if let collect {
        lists.missing = stillP
        lists.copyFiles = c
        lists.extra = onlyC.enumerated().filter { !usedCopy.contains($0.offset) }.map(\.element)
        for f in c { if let l = FreeFileSync.library(f.path) { lists.copyLibraries[l, default: 0] += 1 } }
        collect(lists)
    }
    var exP: [DiffFile] = [], exC: [DiffFile] = []
    for f in stillP {
        r.onlyPrimary.add(f.size); bump(f.path, \.onlyPrimary, f.size)
        if exP.count < 1000 { exP.append(DiffFile(path: f.path, size: f.size, mtime: f.mtime)) }
    }
    for (k, f) in onlyC.enumerated() where !usedCopy.contains(k) {
        r.onlyCopy.add(f.size); bump(f.path, \.onlyCopy, f.size)
        if exC.count < 1000 { exC.append(DiffFile(path: f.path, size: f.size, mtime: f.mtime)) }
    }
    r.folders = folders.values.sorted { ($0.identical.bytes + $0.onlyPrimary.bytes + $0.different.bytes + $0.moved.bytes) > ($1.identical.bytes + $1.onlyPrimary.bytes + $1.different.bytes + $1.moved.bytes) }
    r.examples = ["only_primary": exP, "only_copy": exC, "different": different, "moved": moved]
    return r
}

// MARK: - Suggestions

struct BackupSuggestion: Encodable {
    var primary: String
    var copy: String
    var reason: String
}

enum Pairing {
    static let markers = ["BCKUP", "BCKP", "BACKUP", "BACKUPS", "COPY", "COPIA", "BK", "B", "2", "BIS"]

    /// Name without punctuation and without a trailing copy marker; `isCopy` when a marker was found.
    static func base(_ name: String) -> (base: String, isCopy: Bool) {
        let words = name.uppercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        if words.count > 1, let last = words.last, markers.contains(last) { return (words.dropLast().joined(), true) }
        return (words.joined(), false)
    }

    /// Share of the smaller volume's files (by path and size) also present on the other.
    static func overlap(_ a: [FileEntry], _ b: [FileEntry]) -> Double {
        let (small, big) = a.count <= b.count ? (a, b) : (b, a)
        guard !small.isEmpty else { return 0 }
        let set = Set(big.map { "\($0.path)\t\($0.size)" })
        return Double(small.filter { set.contains("\($0.path)\t\($0.size)") }.count) / Double(small.count)
    }
}

// MARK: - Super drive: every scanned volume merged into one tree

final class SuperTree {
    struct Holder { var volume: String; var size: Int64; var mtime: Int64; var physical: String? = nil }   // physical: path on the volume when it differs
    struct Entry { var path: String; var holders: [Holder] }     // two different files can have the same path here
    struct Folder {
        var files = 0, bytes: Int64 = 0, newest: Int64 = 0
        var single = 0, singleBytes: Int64 = 0         // files with only one copy anywhere
        var bucketFiles = [0, 0, 0], bucketBytes: [Int64] = [0, 0, 0]   // files with 1, 2, 3+ copies
        var volumes: [String: Int] = [:]               // files per contributing volume
        var subfolders: Set<String> = []
        var direct: [Int] = []
    }
    var entries: [Entry] = []
    var folders: [String: Folder] = ["": Folder()]
    var copies: [Int] = []                             // per entry: physical drives holding its main version (any folder)
    var elsewhere: [Int: [(volume: String, path: String)]] = [:]   // per entry: copies on other drives, other folders (≤ 20)
    /// Every place of each file held by 3 or more drives (by copy key): what the Copies tab can suggest to delete.
    struct Loc { var volume: String; var path: String; var physical: String? }
    struct Multi { var size: Int64; var mtime: Int64; var locs: [Loc] }
    var multi: [Multi] = []
    /// Per entry: whether it stands for its file (the first of its copies' paths), to count each file once.
    var canonical: [Bool] = []

    /// What makes two files copies: same file name, same name of the folder they are in, same size and date.
    static func copyKey(_ path: String, _ size: Int64, _ mtime: Int64) -> String {
        guard let last = path.lastIndex(of: "/") else { return "\t\(path)\t\(size)\t\(mtime)" }
        let name = path[path.index(after: last)...]
        let before = path[..<last]
        let folder = before.lastIndex(of: "/").map { before[before.index(after: $0)...] } ?? before
        return "\(folder)\t\(name)\t\(size)\t\(mtime)"
    }

    /// `lists`: per volume, files with their layout path (`path`) and, when different, their physical path.
    /// `extraFolders`: folders to show even when empty (your layout folders).
    init(_ lists: [(volume: String, files: [FileEntry], physical: [String?])], diskOf: [String: String], extraFolders: [String] = []) {
        let total = lists.reduce(0) { $0 + $1.files.count }
        var byPath: [String: [Int]] = [:]; byPath.reserveCapacity(total)
        entries.reserveCapacity(total)
        var locations: [String: [Loc]] = [:]; locations.reserveCapacity(total)     // copy key → places
        for (vol, files, phys) in lists {
            for (n, f) in files.enumerated() {
                let h = Holder(volume: vol, size: f.size, mtime: f.mtime, physical: phys.isEmpty ? nil : phys[n])
                // Copies are counted on the real paths, whatever the structure.
                let real = h.physical ?? f.path, key = SuperTree.copyKey(real, f.size, f.mtime)
                // One entry for a file and its copies, or versions of it at the same real path; others keep their own.
                let k = byPath[f.path]?.first { i in entries[i].holders.contains { o in
                    let r = o.physical ?? entries[i].path
                    return r == real || (o.size == f.size && o.mtime == f.mtime && SuperTree.copyKey(r, o.size, o.mtime) == key)
                } }
                if let k { entries[k].holders.append(h) }
                else { byPath[f.path, default: []].append(entries.count); entries.append(Entry(path: f.path, holders: [h])) }
                locations[key, default: []].append(Loc(volume: vol, path: f.path, physical: h.physical))
            }
        }
        copies = Array(repeating: 1, count: entries.count)
        canonical = Array(repeating: true, count: entries.count)
        // Totals per folder from the files directly in it, then added to every folder above.
        var direct: [String: Folder] = [:]
        for (i, e) in entries.enumerated() {
            let main = e.holders.max { $0.size < $1.size }!
            let locs = locations[SuperTree.copyKey(main.physical ?? e.path, main.size, main.mtime)] ?? []
            let ownDisks = Set(e.holders.map { diskOf[$0.volume] ?? $0.volume })
            copies[i] = Set(locs.map { diskOf[$0.volume] ?? $0.volume }).count     // a copy counts only on another drive
            canonical[i] = !locs.contains { $0.path.utf8.lexicographicallyPrecedes(e.path.utf8) }
            let other = locs.filter { $0.path != e.path && !ownDisks.contains(diskOf[$0.volume] ?? $0.volume) }
            if !other.isEmpty { elsewhere[i] = other.prefix(20).map { ($0.volume, $0.physical ?? $0.path) } }
            let parent = e.path.lastIndex(of: "/").map { String(e.path[..<$0]) } ?? ""
            var n = direct[parent] ?? Folder()
            n.files += 1; n.bytes += main.size; n.newest = max(n.newest, e.holders.map(\.mtime).max() ?? 0)
            if copies[i] <= 1 { n.single += 1; n.singleBytes += main.size }
            let b = min(max(copies[i], 1), 3) - 1
            n.bucketFiles[b] += 1; n.bucketBytes[b] += main.size
            for h in e.holders { n.volumes[h.volume, default: 0] += 1 }
            n.direct.append(i)
            direct[parent] = n
        }
        for (k, locs) in locations where Set(locs.map { diskOf[$0.volume] ?? $0.volume }).count >= 3 {
            let f = k.split(separator: "\t", omittingEmptySubsequences: false)
            multi.append(Multi(size: Int64(f[f.count - 2]) ?? 0, mtime: Int64(f[f.count - 1]) ?? 0, locs: locs))
        }
        func add(_ a: Folder, to n: inout Folder) {
            n.files += a.files; n.bytes += a.bytes; n.newest = max(n.newest, a.newest)
            n.single += a.single; n.singleBytes += a.singleBytes
            for b in 0..<3 { n.bucketFiles[b] += a.bucketFiles[b]; n.bucketBytes[b] += a.bucketBytes[b] }
            for (v, c) in a.volumes { n.volumes[v, default: 0] += c }
        }
        folders = ["": Folder()]
        for (p, a) in direct {
            var me = folders[p] ?? Folder(); add(a, to: &me); me.direct = a.direct; folders[p] = me
            var cur = p
            while !cur.isEmpty {
                let slash = cur.lastIndex(of: "/")
                let par = slash.map { String(cur[..<$0]) } ?? ""
                let name = slash.map { String(cur[cur.index(after: $0)...]) } ?? cur
                var pn = folders[par] ?? Folder(); add(a, to: &pn); pn.subfolders.insert(name); folders[par] = pn
                cur = par
            }
        }
        // Your layout folders, also when empty.
        for f in extraFolders {
            var parent = ""
            for c in f.split(separator: "/") {
                folders[parent, default: Folder()].subfolders.insert(String(c))
                parent = parent.isEmpty ? String(c) : parent + "/" + c
                if folders[parent] == nil { folders[parent] = Folder() }
            }
        }
    }
}
