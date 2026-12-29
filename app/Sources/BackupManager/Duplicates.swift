import Foundation

/// The Duplicates tab: files that are more than once on the same physical drive. Two volumes on one drive count as that
/// drive, and all the scanned folders of a Mac as one drive; the same file on two drives is a copy (Copies tab), never
/// a duplicate. Same file = the same rule as copies (SuperTree.copyKey), on the real paths. Only reports.

struct DuplicatesView: Encodable {
    struct Drive: Encodable {
        var id: String; var label: String
        var files = 0                 // different files that are there more than once
        var extra = Tally()           // their copies beyond the first
    }
    struct Group: Encodable { var folders: [String]; var files: Int; var extra: Tally }
    struct File: Encodable { var name: String; var size: Int64; var mtime: Int64; var places: [String] }
    var drives: [Drive]               // every scanned drive, the most duplicated space first
    var drive: Drive?                 // the one asked for, with:
    var groups: [Group] = []          // the sets of folders holding the same files, largest first (at most 200)
    var groupsTotal = 0
    var list: [File] = []             // its files, largest first (at most 1000)
}

extension API {
    /// All drives, or one drive (`id`) with its duplicated files.
    func duplicatesView(_ id: String?) throws -> DuplicatesView {
        let vols = db.activeVolumes(), folders = db.folders()
        var members: [String: [String]] = [:]         // physical drive → its scanned volumes or Mac folders
        for (u, v) in vols where db.fileListStamp(u) != nil { members[v.diskId, default: []].append(u) }
        for (u, f) in folders where db.fileListStamp(u) != nil { members[Machine.diskKey(f.machine), default: []].append(u) }
        guard !members.isEmpty else { throw AppError("No volume has been scanned yet.") }
        let disks = db.disks()
        func label(_ disk: String) -> String { disks[disk]?.label ?? folders[members[disk]![0]]?.machine ?? disk }

        if let id {
            guard let m = members[id] else { throw AppError("This drive has not been scanned yet.") }
            var v = DuplicatesView(drives: [], drive: .init(id: id, label: label(id)))
            var groups: [[String]: (Int, Tally)] = [:]
            for f in try duplicates(m.sorted(), vols, folders) {
                v.drive!.files += 1
                let parents = Set(f.places.map { p in p.lastIndex(of: "/").map { String(p[..<$0]) } ?? "" }).sorted()
                var g = groups[parents] ?? (0, Tally())
                g.0 += 1
                for _ in 1..<f.places.count { v.drive!.extra.add(f.size); g.1.add(f.size) }
                groups[parents] = g
                v.list.append(f)
            }
            v.groupsTotal = groups.count
            v.groups = groups.map { .init(folders: $0.key, files: $0.value.0, extra: $0.value.1) }
                .sorted { ($0.extra.bytes, $0.extra.files, $1.folders[0]) > ($1.extra.bytes, $1.extra.files, $0.folders[0]) }.prefix(200).map { $0 }
            v.list = v.list.sorted { ($0.size, $1.places[0]) > ($1.size, $0.places[0]) }.prefix(1000).map { $0 }
            return v
        }
        let all = try members.map { disk, m -> DuplicatesView.Drive in
            var d = DuplicatesView.Drive(id: disk, label: label(disk))
            for f in try duplicates(m, vols, folders) { d.files += 1; for _ in 1..<f.places.count { d.extra.add(f.size) } }
            return d
        }
        return DuplicatesView(drives: all.sorted { ($0.extra.bytes, $0.extra.files, $1.label) > ($1.extra.bytes, $1.extra.files, $0.label) })
    }

    /// The files that are more than once on these volumes or Mac folders (all of one physical drive).
    private func duplicates(_ members: [String], _ vols: [String: VolumeRecord], _ folders: [String: FolderRecord]) throws -> [DuplicatesView.File] {
        struct Stamp: Hashable { var size: Int64; var mtime: Int64 }
        let lists = try members.map { ($0, try tree($0).files) }
        // Only files sharing size and date with another can be duplicates: their keys are the only ones built.
        var count: [Stamp: Int] = [:]; count.reserveCapacity(lists.reduce(0) { $0 + $1.1.count })
        for (_, files) in lists { for f in files { count[Stamp(size: f.size, mtime: f.mtime), default: 0] += 1 } }
        var found: [String: DuplicatesView.File] = [:]
        for (id, files) in lists {
            // The place shown: with the volume's name when the drive has several; the full path on a Mac.
            let mac = folders[id], prefix = mac.map { $0.path + "/" } ?? (lists.count > 1 ? (vols[id]?.name ?? id) + "/" : "")
            for f in files where count[Stamp(size: f.size, mtime: f.mtime)]! > 1 {
                // A Mac folder's own name is the parent of its top-level files, as for copies.
                let key = SuperTree.copyKey(mac.map { $0.name + "/" + f.path } ?? f.path, f.size, f.mtime), place = prefix + f.path
                if found[key] == nil {
                    found[key] = .init(name: f.path.lastIndex(of: "/").map { String(f.path[f.path.index(after: $0)...]) } ?? f.path, size: f.size, mtime: f.mtime, places: [place])
                } else if mac == nil || !found[key]!.places.contains(place) {     // a listed Mac folder inside another: one file
                    found[key]!.places.append(place)
                }
            }
        }
        return found.values.filter { $0.places.count > 1 }.map { var f = $0; f.places.sort(); return f }
    }
}
