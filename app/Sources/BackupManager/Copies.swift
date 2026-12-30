import AppKit
import Foundation

/// The Copies tab: files by number of copies (1, 2, 3+ drives, a Mac counting as one drive) and, for files with 3+
/// copies, what can go. A *complete backup* of a file is a backup (data/backups.json) whose primary and every copy
/// hold it. When a complete backup holds a file:
///   mac     its copies in Mac folders can be deleted from the Mac
///   extra   its copies on drives outside every complete backup can be deleted there, to free space
///   backup  with two or more complete backups, it can be deleted from one of them (the user chooses which)
/// Deleting = a FreeFileSync job to review: an empty folder on the left, the place on the right, a filter naming each
/// file, and "delete what is only on the right" to the Trash. Files inside libraries (Photos, Lightroom…) and
/// names FreeFileSync cannot filter exactly are left out.

struct CopiesView: Encodable {
    struct Bucket: Encodable { var copies: String; var files: Int; var bytes: Int64 }
    struct Row: Encodable { var name: String; var files: Int; var bytes: Int64 }
    struct File: Encodable { var path: String; var size: Int64; var mtime: Int64; var places: [String] }
    struct Target: Encodable {        // one job: delete these files from one place
        var place: String; var label: String; var files: Int; var bytes: Int64
        var here: Bool                // a Mac folder this Mac and account can reach, or a connected volume
        var note: String?             // why not here
    }
    struct Choice: Encodable {        // files held by several complete backups: remove from one of them
        var key: String
        var backups: [[String]]       // [backup id, name]
        var files: Int; var bytes: Int64
        var targets: [String: [Target]]   // backup id → its volumes
        var examples: [File]
    }
    struct Plan: Encodable {
        var mac: [Target] = [], extra: [Target] = []
        var macTally = Tally(), extraTally = Tally()
        var macExamples: [File] = [], extraExamples: [File] = []
        var choices: [Choice] = []
        var noBackup = Tally()        // 3+ copies but no complete backup holds them: nothing suggested
        var noBackupExamples: [File] = []
        var skipped = Tally()         // inside a library, or a name FreeFileSync cannot filter exactly
    }
    var buckets: [Bucket]
    var filter: String
    var total: Tally
    var places: [Row]                 // where they are (combinations of drives), largest first
    var folders: [Row]                // by folder (two levels of the Super drive), largest first
    var files: [File]                 // first 1000
    var plan: Plan?                   // 3+ only
}

extension API {
    /// Files of one copy bucket ("1", "2", "3+"), with the deletion plan for "3+".
    func copiesView(_ filter: String) throws -> CopiesView {
        let t = try superTree()
        let want = ["1": 1, "2": 2, "3+": 3][filter] ?? 1
        var labels: [String: String] = [:]
        func label(_ u: String) -> String { if let l = labels[u] { return l }; let l = volumeLabel(u); labels[u] = l; return l }
        var bf = [0, 0, 0], bb: [Int64] = [0, 0, 0]
        var total = Tally(), places: [String: (Int, Int64)] = [:], folders: [String: (Int, Int64)] = [:]
        var files: [CopiesView.File] = []
        for (i, e) in t.entries.enumerated() {
            guard t.canonical[i] else { continue }       // each file once, wherever its copies are
            let b = min(max(t.copies[i], 1), 3), size = e.holders.map(\.size).max() ?? 0
            bf[b - 1] += 1; bb[b - 1] += size
            guard b == want else { continue }
            total.add(size)
            let where_ = Set(e.holders.map { label($0.volume) } + (t.elsewhere[i] ?? []).map { label($0.volume) }).sorted()
            places[where_.joined(separator: " + "), default: (0, 0)].0 += 1; places[where_.joined(separator: " + "), default: (0, 0)].1 += size
            let top = e.path.split(separator: "/").dropLast().prefix(2).joined(separator: "/")
            folders[top, default: (0, 0)].0 += 1; folders[top, default: (0, 0)].1 += size
            if files.count < 1000 { files.append(.init(path: e.path, size: size, mtime: e.holders[0].mtime, places: where_)) }
        }
        func rows(_ d: [String: (Int, Int64)], _ n: Int) -> [CopiesView.Row] {
            d.map { .init(name: $0.key, files: $0.value.0, bytes: $0.value.1) }.sorted { ($0.bytes, $1.name) > ($1.bytes, $0.name) }.prefix(n).map { $0 }
        }
        return CopiesView(buckets: (0..<3).map { .init(copies: ["1", "2", "3+"][$0], files: bf[$0], bytes: bb[$0]) },
                          filter: ["1", "2", "3+"][want - 1], total: total, places: rows(places, 40), folders: rows(folders, 60),
                          files: files, plan: want == 3 ? copiesPlan(t, label, fresh: false).view : nil)
    }

    /// What can be deleted, with the full file lists behind each target (keyed "mac:<place>", "extra:<place>",
    /// "backup:<choice key>:<backup id>:<place>").
    func copiesPlan(_ t: SuperTree, _ label: (String) -> String, fresh: Bool) -> (view: CopiesView.Plan, lists: [String: [FileEntry]]) {
        let backups = db.backups().values.filter { !$0.copies.isEmpty }.sorted { $0.name < $1.name }
        let macFolders = db.folders()
        let mounts = Dictionary(Hardware.connected(fresh: fresh).flatMap(\.volumes).map { ($0.uuid, $0.mount) }, uniquingKeysWith: { a, _ in a })
        var lists: [String: [FileEntry]] = [:]
        var v = CopiesView.Plan()
        var choices: [String: (ids: [String], tally: Tally, examples: [CopiesView.File])] = [:]
        // The path on the place itself: physical when the layout moved it, without the Mac folder's own name.
        func onPlace(_ l: SuperTree.Loc) -> String {
            let p = l.physical ?? l.path
            if let f = macFolders[l.volume], p.hasPrefix(f.name + "/") { return String(p.dropFirst(f.name.count + 1)) }
            return p
        }
        func file(_ m: SuperTree.Multi) -> CopiesView.File {
            .init(path: m.locs[0].path, size: m.size, mtime: m.mtime, places: Set(m.locs.map { label($0.volume) }).sorted())
        }
        let deletable = FreeFileSync.deletable
        for m in t.multi {
            let held = Set(m.locs.map(\.volume))
            let complete = backups.filter { b in held.contains(b.primary) && b.copies.allSatisfy(held.contains) }
            guard !complete.isEmpty else {
                v.noBackup.add(m.size); if v.noBackupExamples.count < 300 { v.noBackupExamples.append(file(m)) }
                continue
            }
            let inComplete = Set(complete.flatMap { [$0.primary] + $0.copies })
            var skipped = false, mac = false, extra = false
            for l in m.locs where !inComplete.contains(l.volume) {
                let p = onPlace(l)
                guard deletable(p) else { skipped = true; continue }
                let isMac = macFolders[l.volume] != nil
                lists[(isMac ? "mac:" : "extra:") + l.volume, default: []].append(FileEntry(path: p, size: m.size, mtime: m.mtime))
                if isMac { mac = true } else { extra = true }
            }
            if mac { v.macTally.add(m.size); if v.macExamples.count < 300 { v.macExamples.append(file(m)) } }
            if extra { v.extraTally.add(m.size); if v.extraExamples.count < 300 { v.extraExamples.append(file(m)) } }
            if complete.count >= 2 {
                let key = complete.map(\.id).joined(separator: "+")
                var c = choices[key] ?? (complete.map(\.id), Tally(), [])
                c.tally.add(m.size); if c.examples.count < 300 { c.examples.append(file(m)) }
                choices[key] = c
                for b in complete {
                    for vol in [b.primary] + b.copies {
                        for l in m.locs where l.volume == vol {
                            let p = onPlace(l)
                            if deletable(p) { lists["backup:\(key):\(b.id):\(vol)", default: []].append(FileEntry(path: p, size: m.size, mtime: m.mtime)) }
                            else { skipped = true }
                        }
                    }
                }
            }
            if skipped { v.skipped.add(m.size) }
        }
        func target(_ place: String, _ files: [FileEntry]) -> CopiesView.Target {
            var x = CopiesView.Target(place: place, label: label(place), files: files.count, bytes: files.reduce(0) { $0 + $1.size }, here: true)
            if let f = macFolders[place] {
                if !db.isHere(f) { x.here = false; x.note = "on \(f.machine), account \(f.user): open the job there" }
            } else if mounts[place] == nil { x.here = false; x.note = "connect the drive" }
            return x
        }
        for (k, files) in lists {
            let parts = k.split(separator: ":", maxSplits: 1).map(String.init)
            if parts[0] == "mac" { v.mac.append(target(parts[1], files)) }
            if parts[0] == "extra" { v.extra.append(target(parts[1], files)) }
        }
        v.mac.sort { $0.bytes > $1.bytes }; v.extra.sort { $0.bytes > $1.bytes }
        let names = Dictionary(backups.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        v.choices = choices.map { key, c in
            var targets: [String: [CopiesView.Target]] = [:]
            for id in c.ids {
                guard let b = names[id] else { continue }
                targets[id] = ([b.primary] + b.copies).compactMap { vol in lists["backup:\(key):\(id):\(vol)"].map { target(vol, $0) } }
            }
            return CopiesView.Choice(key: key, backups: c.ids.map { [$0, names[$0]?.name ?? $0] }, files: c.tally.files, bytes: c.tally.bytes,
                                     targets: targets, examples: c.examples)
        }.sorted { $0.bytes > $1.bytes }
        return (v, lists)
    }

    /// Write the FreeFileSync job that deletes one target's files and open it (or show it in Finder).
    /// `list`: "mac:<place>", "extra:<place>" or "backup:<choice>:<backup id>:<place>".
    func openDeleteJob(_ list: String, reveal: Bool) throws -> String {
        guard FileManager.default.fileExists(atPath: FreeFileSync.app) else { throw AppError("FreeFileSync is not in Applications.") }
        let t = try superTree()
        let (_, lists) = copiesPlan(t, volumeLabel, fresh: true)
        guard let files = lists[list], !files.isEmpty else { throw AppError("Nothing to delete there any more: rescan and look again.") }
        let place = String(list.split(separator: ":").last!)
        let root: String, label = volumeLabel(place)
        if let f = db.folders()[place] {
            guard db.isHere(f) else { throw AppError("\(f.name) is on \(f.machine) (account \(f.user)): open the job there.") }
            root = f.path
        } else {
            guard let m = Hardware.connected(fresh: true).flatMap(\.volumes).first(where: { $0.uuid == place })?.mount else { throw AppError("Connect \(label) first.") }
            root = m
        }
        let why = list.hasPrefix("mac:") ? "a complete backup (primary and copy) holds them" :
                  list.hasPrefix("extra:") ? "a complete backup (primary and copy) holds them; this drive is not part of it" :
                  "another complete backup holds them too"
        let job = SyncJob(kind: "delete", title: "Delete from \(label)", intent: "\(files.count) files that have 3 or more copies: \(why). Review the list, then Synchronize: they go to the Trash.",
                          effects: [], files: files.count, bytes: files.reduce(0) { $0 + $1.size }, places: [],
                          include: files.map { FreeFileSync.item($0.path).text }.sorted())
        return try writeDeleteJob(job, root: root, name: "Delete from \(label)", reveal: reveal)
    }

    /// Write a *delete* job for a volume or Mac folder (an empty folder on the left) and open it, or show it in Finder.
    func writeDeleteJob(_ job: SyncJob, root: String, name: String, reveal: Bool) throws -> String {
        guard FileManager.default.fileExists(atPath: FreeFileSync.app) else { throw AppError("FreeFileSync is not in Applications.") }
        let dir = jobsDir.deletingLastPathComponent().appendingPathComponent("freefilesync")
        let empty = dir.appendingPathComponent("Empty (keep empty)")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        guard (try FileManager.default.contentsOfDirectory(atPath: empty.path)).filter({ $0 != ".DS_Store" }).isEmpty else {
            throw AppError("\(empty.path) must stay empty (it is the left side of delete jobs): empty it first.")
        }
        let name = name.map { "/:".contains($0) ? "-" : $0 }
        let url = dir.appendingPathComponent(String(name) + ".ffs_gui")
        TrashFolder.expect(root)
        try Data(FreeFileSync.xml(job, left: empty.path, right: root).utf8).write(to: url, options: .atomic)
        DispatchQueue.main.async {
            if reveal { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            else { NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: FreeFileSync.app), configuration: .init()) }
        }
        return url.path
    }
}
