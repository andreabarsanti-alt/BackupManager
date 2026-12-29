import Foundation

/// Empty folders of a connected volume (Volume content), found by looking at the drive now, and moved to the Trash when the
/// user asks. Empty: nothing inside but empty folders and the small files Finder, Windows and Picasa leave in every folder
/// they show (`junk`). Only the outermost folder is given. Anything in doubt counts as content: other hidden files and
/// folders, links, other volumes, packages and libraries (an empty folder inside may matter to its app), and names that
/// cannot be read (damaged or no permission).
enum EmptyFolders {
    struct Found: Codable {
        var path: String              // relative to the volume
        var junk: Int                 // the leftover files inside, at any depth; 0 = really empty
    }

    static let junkNames: Set<String> = [".ds_store", ".localized", "desktop.ini", "thumbs.db", "ehthumbs.db", "ehthumbs_vista.db", ".picasa.ini", "picasa.ini"]
    static func isJunk(_ name: String, _ size: Int64) -> Bool {
        // Thumbs.db can be several MB; an orphan ._ file that large is somebody's data.
        junkNames.contains(name.lowercased()) || (name.hasPrefix("._") && size < 1_000_000)
    }

    static func find(_ mount: String) -> [Found] {
        var s = stat()
        guard lstat(mount, &s) == 0 else { return [] }
        var out: [Found] = []
        _ = look(mount, "", s.st_dev, &out)
        return out.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// Still empty now: the number of leftover files, or nil when there is something inside, or it is not a folder to touch.
    static func check(_ mount: String, _ rel: String) -> Int? {
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var s = stat()
        guard lstat(mount, &s) == 0 else { return nil }
        let dev = s.st_dev
        var p = mount
        for (i, name) in parts.enumerated() {
            guard !name.isEmpty, name != ".", name != ".." else { return nil }
            p += "/" + name
            guard lstat(p, &s) == 0, s.st_mode & S_IFMT == S_IFDIR, s.st_dev == dev, enters(name, p, top: i == 0) else { return nil }
        }
        var inner: [Found] = []
        return look(p, rel, dev, &inner)
    }

    /// Whether a folder is looked into at all.
    private static func enters(_ name: String, _ path: String, top: Bool) -> Bool {
        if name.hasPrefix(".") || (top && (Scanner.systemNames.contains(name) || name == "Backups.backupdb")) { return false }
        if let dot = name.lastIndex(of: "."), Scanner.libraryExtensions.contains(name[name.index(after: dot)...].lowercased()) { return false }
        return autoreleasepool { (try? URL(fileURLWithPath: path, isDirectory: true).resourceValues(forKeys: [.isPackageKey]))?.isPackage == false }
    }

    /// The leftover files in a folder with nothing else, or nil. The empty folders inside one that is not empty go to `out`.
    private static func look(_ path: String, _ rel: String, _ dev: dev_t, _ out: inout [Found]) -> Int? {
        guard let names = list(path) else { return nil }
        var empty = true, junk = 0, inside: [Found] = []
        for n in names {
            let p = path + "/" + n
            var s = stat()
            guard lstat(p, &s) == 0 else { empty = false; continue }
            switch s.st_mode & S_IFMT {
            case S_IFREG where isJunk(n, Int64(s.st_size)): junk += 1
            case S_IFDIR where s.st_dev == dev && enters(n, p, top: rel.isEmpty):
                let r = rel.isEmpty ? n : rel + "/" + n
                if let j = look(p, r, dev, &out) { inside.append(Found(path: r, junk: j)); junk += j } else { empty = false }
            default: empty = false
            }
        }
        if empty && !rel.isEmpty { return junk }
        out += inside
        return nil
    }

    /// Every name in a folder; nil when it could not be read to the end.
    private static func list(_ path: String) -> [String]? {
        guard let d = opendir(path) else { return nil }
        defer { closedir(d) }
        var out: [String] = []
        while true {
            errno = 0
            guard let e = readdir(d) else { return errno == 0 ? out : nil }
            let n = withUnsafePointer(to: &e.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: Int(e.pointee.d_namlen) + 1) { String(cString: $0) } }
            if n != "." && n != ".." { out.append(n) }
        }
    }

    struct Cleaned: Encodable { var moved = 0; var kept = 0; var failed: [String] = []; var hidden = false }   // kept: no longer empty

    /// Move these folders to the volume's Trash, each looked at again just before.
    static func clean(_ mount: String, _ paths: [String]) -> Cleaned {
        var r = Cleaned()
        for p in paths {
            autoreleasepool {
                guard check(mount, p) != nil else { r.kept += 1; return }
                do { try TrashFolder.move(mount + "/" + p, on: mount); r.moved += 1 }
                catch { r.failed.append("\(p): \(error.localizedDescription)") }
            }
        }
        r.hidden = TrashFolder.hidden(mount)          // TrashFolder: not in the Finder's Trash until reconnected
        return r
    }
}

extension API {
    /// None for a volume that is not connected or cannot be written.
    func emptyFolders(_ uuid: String) -> [EmptyFolders.Found] {
        guard let m = Hardware.connected().flatMap(\.volumes).first(where: { $0.uuid == uuid })?.mount, access(m, W_OK) == 0 else { return [] }
        return EmptyFolders.find(m)
    }

    func cleanEmptyFolders(_ uuid: String, _ paths: [String]) throws -> EmptyFolders.Cleaned {
        guard db.volumes()[uuid] != nil else { throw AppError("Unknown volume.") }
        guard !scanningVolumes().contains(uuid) else { throw AppError("Wait for the scan to finish first.") }
        return EmptyFolders.clean(try currentRoot(uuid), paths)
    }
}
