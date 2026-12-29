import AppKit
import Foundation

/// The Duplicates tab: files that are more than once on the same physical drive. Two volumes on one drive count as that
/// drive, and all the scanned folders of a Mac as one drive; the same file on two drives is a copy (Copies tab), never
/// a duplicate. Same file = the same rule as copies (SuperTree.copyKey), on the real paths.
/// Files are grouped by the folders that hold the same things: the part their paths end with in common is dropped, so
/// Books/Sheet Music/Real Books and Mobile/Sheet Music/Real Books are "Books" and "Mobile". For each group the user
/// chooses the folders to remove the duplicates from; one FreeFileSync *delete* job then does all of them, as in the Copies tab.

struct DuplicatesView: Encodable {
    struct Drive: Encodable {
        var id: String; var label: String
        var files = 0                 // different files that are there more than once
        var extra = Tally()           // their copies beyond the first
    }
    struct Place: Encodable, Hashable {
        var volume: String            // volume UUID or Mac folder id
        var path: String              // on it; "" = its top
        var shown: String             // with the volume's name when the drive has several; the full path on a Mac
    }
    struct Folder: Encodable {
        var place: Place
        var removable: Tally          // the duplicates a job can remove from here
        var here: Bool; var note: String?     // connected (or a Mac folder of this Mac and account), or why not
    }
    struct Group: Encodable { var id: String; var folders: [Folder]; var files: Int; var extra: Tally }
    struct File: Encodable { var name: String; var size: Int64; var mtime: Int64; var places: [Place] }
    var drives: [Drive]               // every scanned drive, the most duplicated space first
    var drive: Drive?                 // the one asked for, with:
    var groups: [Group] = []          // largest first (at most 200)
    var groupsTotal = 0
    var list: [File] = []             // its files, largest first (at most 1000)
}

extension API {
    private typealias Place = DuplicatesView.Place

    /// The scanned volumes and Mac folders of each physical drive.
    private func driveMembers() -> [String: [String]] {
        var members: [String: [String]] = [:]
        for (u, v) in db.activeVolumes() where db.fileListStamp(u) != nil { members[v.diskId, default: []].append(u) }
        for (u, f) in db.folders() where db.fileListStamp(u) != nil { members[Machine.diskKey(f.machine), default: []].append(u) }
        return members.mapValues { $0.sorted() }
    }

    /// All drives, or one drive (`id`) with its duplicated files.
    func duplicatesView(_ id: String?) throws -> DuplicatesView {
        let members = driveMembers(), disks = db.disks(), folders = db.folders()
        guard !members.isEmpty else { throw AppError("No volume has been scanned yet.") }
        func label(_ disk: String) -> String { disks[disk]?.label ?? folders[members[disk]![0]]?.machine ?? disk }

        if let id {
            guard let m = members[id] else { throw AppError("This drive has not been scanned yet.") }
            var v = DuplicatesView(drives: [], drive: .init(id: id, label: label(id)))
            let files = try duplicates(m), groups = duplicateGroups(files)
            for f in files { v.drive!.files += 1; for _ in 1..<f.places.count { v.drive!.extra.add(f.size) } }
            let mounts = Dictionary(Hardware.connected().flatMap(\.volumes).map { ($0.uuid, $0.mount) }, uniquingKeysWith: { a, _ in a })
            v.groupsTotal = groups.count
            v.groups = groups.map { key, g in
                var extra = Tally()
                for f in g.files { for _ in 1..<f.places.count { extra.add(f.size) } }
                return .init(id: key, folders: g.roots.enumerated().map { i, root in
                    var t = Tally()
                    for f in g.files where FreeFileSync.deletable(f.places[i].path) { t.add(f.size) }
                    var note: String?
                    if let f = folders[root.volume] { if !db.isHere(f) { note = "on \(f.machine), account \(f.user): open the job there" } }
                    else if mounts[root.volume] == nil { note = "connect the drive" }
                    return .init(place: root, removable: t, here: note == nil, note: note)
                }, files: g.files.count, extra: extra)
            }.sorted { ($0.extra.bytes, $0.extra.files, $1.id) > ($1.extra.bytes, $1.extra.files, $0.id) }.prefix(200).map { $0 }
            v.list = files.sorted { ($0.size, $1.places[0].shown) > ($1.size, $0.places[0].shown) }.prefix(1000).map { $0 }
            return v
        }
        let all = try members.map { disk, m -> DuplicatesView.Drive in
            var d = DuplicatesView.Drive(id: disk, label: label(disk))
            for f in try duplicates(m) { d.files += 1; for _ in 1..<f.places.count { d.extra.add(f.size) } }
            return d
        }
        return DuplicatesView(drives: all.sorted { ($0.extra.bytes, $0.extra.files, $1.label) > ($1.extra.bytes, $1.extra.files, $0.label) })
    }

    /// The files that are more than once on these volumes or Mac folders (all of one physical drive).
    private func duplicates(_ members: [String]) throws -> [DuplicatesView.File] {
        struct Stamp: Hashable { var size: Int64; var mtime: Int64 }
        let vols = db.volumes(), folders = db.folders()
        let lists = try members.map { ($0, try tree($0).files) }
        // Only files sharing size and date with another can be duplicates: their keys are the only ones built.
        var count: [Stamp: Int] = [:]; count.reserveCapacity(lists.reduce(0) { $0 + $1.1.count })
        for (_, files) in lists { for f in files { count[Stamp(size: f.size, mtime: f.mtime), default: 0] += 1 } }
        var found: [String: DuplicatesView.File] = [:]
        for (id, files) in lists {
            let mac = folders[id], prefix = mac.map { $0.path + "/" } ?? (lists.count > 1 ? (vols[id]?.name ?? id) + "/" : "")
            for f in files where count[Stamp(size: f.size, mtime: f.mtime)]! > 1 {
                // A Mac folder's own name is the parent of its top-level files, as for copies.
                let key = SuperTree.copyKey(mac.map { $0.name + "/" + f.path } ?? f.path, f.size, f.mtime)
                let place = Place(volume: id, path: f.path, shown: prefix + f.path)
                if found[key] == nil {
                    found[key] = .init(name: f.path.lastIndex(of: "/").map { String(f.path[f.path.index(after: $0)...]) } ?? f.path, size: f.size, mtime: f.mtime, places: [place])
                } else if mac == nil || !found[key]!.places.contains(where: { $0.shown == place.shown }) {     // a listed Mac folder inside another: one file
                    found[key]!.places.append(place)
                }
            }
        }
        return found.values.filter { $0.places.count > 1 }.map { var f = $0; f.places.sort { $0.shown < $1.shown }; return f }
    }

    /// Files by the folders holding them, without the end their paths have in common. `files[n].places[i]` is in `roots[i]`.
    private func duplicateGroups(_ files: [DuplicatesView.File]) -> [String: (roots: [Place], files: [DuplicatesView.File])] {
        var groups: [String: (roots: [Place], files: [DuplicatesView.File])] = [:]
        for f in files {
            let paths = f.places.map { $0.path.split(separator: "/", omittingEmptySubsequences: false) }
            var n = 0
            while paths.allSatisfy({ $0.count > n && $0[$0.count - 1 - n] == paths[0][paths[0].count - 1 - n] }) {
                n += 1
                if paths.contains(where: { $0.count == n }) { break }
            }
            let pairs = zip(f.places, paths).map { p, c -> (root: Place, file: Place) in
                let r = c.dropLast(max(n, 1)).joined(separator: "/")
                return (Place(volume: p.volume, path: r, shown: String(p.shown.dropLast(p.path.count - r.count))), p)
            }.sorted { ($0.root.shown, $0.file.shown) < ($1.root.shown, $1.file.shown) }
            let key = pairs.map { "\($0.root.volume):\($0.root.path)" }.joined(separator: "\n")
            var g = f; g.places = pairs.map(\.file)
            groups[key, default: (pairs.map(\.root), [])].files.append(g)
        }
        return groups
    }

    /// Where a volume or Mac folder is now.
    func currentRoot(_ id: String) throws -> String {
        if let f = db.folders()[id] {
            guard db.isHere(f) else { throw AppError("\(f.name) is on \(f.machine) (account \(f.user)): open it there.") }
            return f.path
        }
        guard let m = Hardware.connected(fresh: true).flatMap(\.volumes).first(where: { $0.uuid == id })?.mount else { throw AppError("Connect \(volumeLabel(id)) first.") }
        return m
    }

    struct DuplicatesPick { var group: String; var from: [Int] }      // `from`: positions of the folders to remove from

    /// Write one FreeFileSync job (one per volume, when a drive has several) that removes the duplicates of the groups chosen
    /// from the folders chosen in each, and open it, or show it in Finder. Looks at the drive first: a file is listed only if
    /// it and at least one other copy, in a folder not chosen, are still there as scanned, so the last one is never removed.
    /// `left`: files not listed for that reason.
    func openDuplicatesJob(drive: String, picks: [DuplicatesPick], reveal: Bool) throws -> (jobs: [String], files: Int, left: Int) {
        guard !picks.isEmpty, picks.allSatisfy({ !$0.from.isEmpty }) else { throw AppError("Choose the folders to remove duplicates from first.") }
        guard Set(picks.map(\.group)).count == picks.count else { throw AppError("The same folders were chosen twice.") }
        let gone = AppError("Some of these duplicates are not in the last scan any more: reload (⌘R) and choose again.")
        guard let m = driveMembers()[drive] else { throw gone }
        let groups = duplicateGroups(try duplicates(m))
        var roots: [String: String] = [:], tried = Set<String>()
        /// The file's identity on its volume, if it is as scanned.
        func asScanned(_ p: Place, _ f: DuplicatesView.File) -> String? {
            var s = stat()
            guard let r = roots[p.volume], lstat(r + "/" + p.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG,
                  Int64(s.st_size) == f.size, Int64(s.st_mtimespec.tv_sec) == f.mtime else { return nil }
            return "\(s.st_dev):\(s.st_ino)"
        }
        var files: [String: [FileEntry]] = [:], folders: [String: [String]] = [:], left = 0       // by volume
        for pick in picks {
            guard let g = groups[pick.group], pick.from.allSatisfy(g.roots.indices.contains) else { throw gone }
            let from = Set(pick.from)
            guard from.count < g.roots.count else { throw AppError("One folder of each group must keep its files.") }
            for i in from { let v = g.roots[i].volume; if roots[v] == nil { roots[v] = try currentRoot(v); tried.insert(v) } }
            for r in g.roots where tried.insert(r.volume).inserted { roots[r.volume] = try? currentRoot(r.volume) }
            for i in from { folders[g.roots[i].volume, default: []].append(g.roots[i].path.isEmpty ? "the top of the drive" : g.roots[i].path) }
            for f in g.files {
                let ids = f.places.map { asScanned($0, f) }
                let staying = Set(f.places.indices.filter { !from.contains($0) }.compactMap { ids[$0] })
                for i in from where FreeFileSync.deletable(f.places[i].path) {
                    // A hard link of the file that stays takes no space: not a duplicate to remove.
                    guard let me = ids[i], !staying.isEmpty, !staying.contains(me) else { left += 1; continue }
                    files[f.places[i].volume, default: []].append(FileEntry(path: f.places[i].path, size: f.size, mtime: f.mtime))
                }
            }
        }
        guard !files.isEmpty else {
            throw AppError(left > 0 ? "Nothing to remove there: the files, or their other copies, are not on the drive as in the last scan. Rescan it and look again." : "None of these files can be removed by a job.")
        }
        var jobs: [String] = []
        for (volume, list) in files.sorted(by: { $0.key < $1.key }) {
            let label = volumeLabel(volume), places = folders[volume]!.sorted()
            let job = SyncJob(kind: "delete", title: "Remove duplicates from \(label)",
                              intent: "\(list.count) files that are also elsewhere on the same drive, removed from: \(places.joined(separator: "; ")). Review the list, then Synchronize: they go to the Trash.",
                              effects: [], files: list.count, bytes: list.reduce(0) { $0 + $1.size }, places: [],
                              include: list.map { FreeFileSync.item($0.path).text }.sorted())
            jobs.append(try writeDeleteJob(job, root: roots[volume]!, name: "Remove duplicates from \(label)", reveal: reveal))
        }
        return (jobs, files.values.reduce(0) { $0 + $1.count }, left)
    }

    /// Show a file or folder of a scanned volume or Mac folder in Finder.
    func showInFinder(_ id: String, _ path: String) throws {
        guard !path.split(separator: "/").contains("..") else { throw AppError("Unknown path.") }
        let root = try currentRoot(id), url = URL(fileURLWithPath: path.isEmpty ? root : root + "/" + path)
        guard FileManager.default.fileExists(atPath: url.path) else { throw AppError("\(path) is not there any more: rescan the drive.") }
        DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }
}
