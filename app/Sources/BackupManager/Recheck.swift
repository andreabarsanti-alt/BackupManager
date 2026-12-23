import Foundation

/// Another app (PhotoCatalog) moved, copied or changed files and names their paths: each one is looked at here and
/// the file lists follow, without a scan. Only what can be seen now is changed: a path on a drive that is not
/// connected (or is another drive with the same name), or on another Mac, is returned as not done.
struct RecheckResult: Encodable {
    var added = 0, removed = 0, modified = 0, same = 0
    var outside = 0                 // in no drive or folder of this app (or never scanned): nothing to record
    var notDone: [String] = []      // recorded here, but can't be seen now: ask again later
}

extension Scanner {
    /// Whether a scan lists the file at `rel` (relative to the root): the rules of `scan`, for one path.
    static func lists(_ rel: String) -> Bool {
        let parts = rel.split(separator: "/", omittingEmptySubsequences: true)
        guard let first = parts.first, let name = parts.last.map(String.init), !systemNames.contains(String(first)),
              name != ".DS_Store", !name.hasPrefix("._"), !isSyncFile(name) else { return false }
        guard let li = parts.dropLast().firstIndex(where: { p in p.lastIndex(of: ".").map { libraryExtensions.contains(p[p.index(after: $0)...].lowercased()) } ?? false }) else { return true }
        if parts[li].lowercased().hasSuffix(".lrdata") { return false }
        for (depth, d) in parts[(li + 1)...].dropLast().map({ $0.lowercased() }).enumerated() {
            if originalFolders.contains(d) { return true }
            if regenerable.contains(d) || d.hasPrefix(".") || depth >= 2 { return false }
        }
        return false
    }
}

extension API {
    private enum Seen { case file(rel: String, entry: FileEntry), gone, notListed, unknown }

    /// What is at `root`/`rel` now. A file is named as the disk names it (another case is the same file).
    private func look(_ root: String, _ realRoot: String, _ rel: String) -> Seen {
        var st = stat()
        guard lstat(root + "/" + rel, &st) == 0 else { return errno == ENOENT || errno == ENOTDIR ? .gone : .unknown }
        guard st.st_mode & S_IFMT == S_IFREG else { return .notListed }
        guard let real = (try? URL(fileURLWithPath: root + "/" + rel).resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath else { return .unknown }
        guard real.hasPrefix(realRoot + "/") else { return .notListed }       // behind a link: a scan doesn't follow it
        let name = String(real.dropFirst(realRoot.count + 1)).precomposedStringWithCanonicalMapping
        guard Scanner.lists(name) else { return .notListed }
        // seconds rounded toward zero, as a scan writes them
        let mtime = Int64(Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
        return .file(rel: name, entry: FileEntry(path: name, size: Int64(st.st_size), mtime: mtime))
    }

    func recheck(_ paths: [String], by: String) throws -> RecheckResult {
        db.lock.lock(); defer { db.lock.unlock() }
        var result = RecheckResult()
        let volumes = db.volumes(), folders = db.folders()
        let mounted = Dictionary(Hardware.connected(fresh: true).flatMap(\.volumes).map { ($0.mount, $0) }, uniquingKeysWith: { a, _ in a })
        let names = Set(volumes.values.map { "/Volumes/" + $0.name.replacingOccurrences(of: "/", with: ":") })
        /// The same text for a path whether its file exists or not (macOS drops /private only when it does).
        func plain(_ p: String) -> String {
            let n = p.precomposedStringWithCanonicalMapping
            return ["/private/tmp/", "/private/var/"].contains(where: n.hasPrefix) ? String(n.dropFirst(8)) : n
        }
        func inside(_ p: String, _ root: String) -> String? { p.hasPrefix(root + "/") ? String(p.dropFirst(root.count + 1)) : nil }

        // list id → its paths
        var work: [String: (root: String, rels: Set<String>)] = [:]
        for raw in Set(paths) {
            let p = plain(raw)
            var known = false, waiting = false
            if p.hasPrefix("/Volumes/") {
                let top = "/Volumes/" + (p.split(separator: "/").dropFirst().first.map(String.init) ?? "")
                let m = mounted.first { $0.key.precomposedStringWithCanonicalMapping == top }
                if let m, volumes[m.value.uuid] != nil, let rel = inside(p, top) {
                    known = true
                    if db.fileListStamp(m.value.uuid) != nil { work[m.value.uuid, default: (m.key, [])].rels.insert(rel) } else { result.outside += 1 }
                } else if names.contains(where: { $0.precomposedStringWithCanonicalMapping == top }) { known = true; waiting = true }
            } else {
                for f in folders.values where db.onThisMac(f) {
                    guard let rel = inside(p, plain(f.path)), db.fileListStamp(f.id) != nil else { continue }
                    known = true
                    if db.isHere(f) { work[f.id, default: (f.path, [])].rels.insert(rel) } else { waiting = true }
                }
            }
            if waiting { result.notDone.append(raw) } else if !known { result.outside += 1 }
        }

        var summary: [String] = []
        for (id, w) in work.sorted(by: { $0.key < $1.key }) {
            let real = realpath(w.root, nil).map { p -> String in defer { free(p) }; return String(cString: p) } ?? w.root
            guard let old = db.fileList(id) else { result.notDone += w.rels.map { w.root + "/" + $0 }; continue }
            var list = Dictionary(old.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
            var gone: [String] = [], put: [FileEntry] = []
            for rel in w.rels.sorted() {
                switch look(w.root, real, rel) {
                case .unknown: result.notDone.append(w.root + "/" + rel)
                case .gone, .notListed: gone.append(rel)
                case .file(let name, let e): if name != rel { gone.append(rel) }; put.append(e)
                }
            }
            // the drive must still be there: files "gone" because it was unplugged are not gone
            if !gone.isEmpty, id.hasPrefix("MAC-") ? !FileManager.default.fileExists(atPath: w.root) : !Hardware.connected(fresh: true).contains(where: { $0.volumes.contains { $0.uuid == id && $0.mount == w.root } }) {
                result.notDone += w.rels.map { w.root + "/" + $0 }; continue
            }
            var left: [FileEntry] = [], came: [FileEntry] = []
            for g in gone { if let e = list.removeValue(forKey: g) { left.append(e) } }
            for e in put {
                if let o = list[e.path] { if o.size == e.size && o.mtime == e.mtime { result.same += 1; continue } } else { came.append(e) }
                list[e.path] = e
            }
            let new = list.values.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
            let c = compareLists(old, new)
            guard c.added.files + c.removed.files + c.modified.files > 0 else { continue }
            try db.saveFileList(id, new)
            try moveChecksums(id, left: left, came: came)
            // in the history: the last scan's record with the totals after this change
            if var r = db.scans(id).last {
                r.scannedAt = isoNow(); r.durationS = 0; r.status = "update"; r.message = "Files changed by \(by)"
                r.files = new.count; r.bytes = new.reduce(0) { $0 + $1.size }
                r.byKind = [:]; for f in new { r.byKind[Kind.of(f.path), default: Tally()].add(f.size) }
                r.errors = []; r.added = c.added; r.removed = c.removed; r.modified = c.modified
                try db.addScan(id, r)
            }
            result.added += c.added.files; result.removed += c.removed.files; result.modified += c.modified.files
            summary.append("\(volumeLabel(id)) +\(c.added.files) −\(c.removed.files) ~\(c.modified.files)")
        }
        if !summary.isEmpty { git.commitData("\(by): " + summary.joined(separator: "; ")) }
        result.notDone.sort()
        return result
    }

    /// A file moved inside a volume keeps its fingerprint: the same size and date as one file that left, and the only
    /// such file, or the one with the same name.
    private func moveChecksums(_ id: String, left: [FileEntry], came: [FileEntry]) throws {
        guard !left.isEmpty, db.hasChecksums(id) else { return }
        var sums = db.checksums(id), pool: [String: [ChecksumEntry]] = [:]
        for f in left { if let c = sums.removeValue(forKey: f.path), c.size == f.size, c.mtime == f.mtime { pool["\(f.size)\t\(f.mtime)", default: []].append(c) } }
        let rivals = Dictionary(grouping: came) { "\($0.size)\t\($0.mtime)" }
        for f in came {
            let k = "\(f.size)\t\(f.mtime)", name = (f.path as NSString).lastPathComponent
            guard let c = pool[k] else { continue }
            let same = c.filter { ($0.path as NSString).lastPathComponent == name }
            guard let pick = same.count == 1 ? same[0] : c.count == 1 && rivals[k]?.count == 1 ? c[0] : nil else { continue }
            sums[f.path] = ChecksumEntry(path: f.path, size: f.size, mtime: f.mtime, sha256: pick.sha256, checked: pick.checked)
        }
        try db.saveChecksums(id, sums)
    }
}
