import Foundation

/// Content of a volume: every file with size and modification time, read by listing the volume
/// (no file is opened). Stored in git as text, one line per file, sorted by path:
///
///   data/files/<volume UUID>.tsv            path ⇥ size ⇥ mtime   (split into data/files/<UUID>/<top folder>.tsv if > 50 MB)
///   data/scans/<volume UUID>.jsonl          one line per scan: totals, file types, skipped, errors, changes
///
/// Inside application libraries (Photos, iPhoto, Aperture, Lightroom, Final Cut, iMovie) only the
/// originals are listed (originals/, Masters/, Original Media/); thumbnails, previews, caches and
/// databases are skipped without being walked, and counted. Hidden files and folders are listed like any other;
/// only what macOS and FreeFileSync keep for themselves on each drive is left out, and counted. See `Skipped`.

struct FileEntry {
    var path: String       // relative to the volume root, Unicode NFC
    var size: Int64
    var mtime: Int64       // seconds since 1970
}

struct Tally: Codable {
    var files: Int = 0
    var bytes: Int64 = 0
    mutating func add(_ size: Int64) { files += 1; bytes += size }
}

struct Skipped: Codable {
    var system = Tally()          // .Spotlight-V100, .fseventsd, .Trashes, $RECYCLE.BIN, … (items at the root, not walked)
    var dsStore = Tally()         // .DS_Store
    var appleDouble = Tally()     // ._name resource forks
    var otherHidden = Tally()     // FreeFileSync's own files (until version 1.5.2: every other name starting with ".")
    var links = Tally()           // symbolic links (not followed)
    var libraryOther: Tally? = Tally()   // inside libraries, not originals: files seen + folders skipped (counted as items)
}

struct ChangeSet: Codable {
    var files = 0
    var bytes: Int64 = 0
    var examples: [String] = []   // at most 200 paths
}

struct ScanRecord: Codable {
    var scannedAt: String
    var durationS: Double
    var status: String            // complete | stopped | failed | update (paths another app changed: Recheck.swift)
    var message: String?
    var device: String
    var mount: String
    var volumeName: String
    var files: Int
    var bytes: Int64
    var folders: Int
    var byKind: [String: Tally]
    var skipped: Skipped
    var errors: [String]          // folders that could not be listed (at most 200)
    var added: ChangeSet?
    var removed: ChangeSet?
    var modified: ChangeSet?
    var usedBytes: Int64?         // space used on the volume when it was scanned
    var logPoint: LogPoint?       // the place in the volume's change log when the scan began (ChangeLog.swift)
    var damaged: [String]?        // files (at most 200) whose name is in a folder but whose record cannot be read: filesystem damage
    var damagedCount: Int?
    var unlisted: [UnlistedPlace]?   // the same, in scans until version 1.7.0; now in LibraryRecord
}

enum Kind {
    static let map: [String: String] = {
        var m: [String: String] = [:]
        for e in ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "gif", "bmp", "webp", "psd", "jxl"] { m[e] = "image" }
        for e in ["cr2", "cr3", "crw", "nef", "nrw", "arw", "srf", "sr2", "dng", "raf", "orf", "rw2", "pef", "srw", "x3f", "3fr", "iiq", "mrw", "erf", "kdc"] { m[e] = "raw" }
        for e in ["mov", "mp4", "m4v", "avi", "mts", "m2ts", "mkv", "3gp", "mpg", "mpeg", "wmv", "dv", "braw", "mxf"] { m[e] = "video" }
        for e in ["mp3", "m4a", "aac", "wav", "aif", "aiff", "flac", "alac", "ogg", "wma", "m4p", "caf"] { m[e] = "audio" }
        for e in ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "rtf", "pages", "numbers", "key", "md", "odt", "ods", "csv", "epub"] { m[e] = "document" }
        for e in ["xmp", "thm", "aae", "lrv", "dop", "pp3"] { m[e] = "sidecar" }
        return m
    }()
    static func of(_ path: String) -> String {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "other" }
        return map[name[name.index(after: dot)...].lowercased()] ?? "other"
    }
}

enum Scanner {
    static let systemNames: Set<String> = [".Spotlight-V100", ".fseventsd", ".Trashes", ".DocumentRevisions-V100", ".DocumentRevisions-V100-bad-1", ".TemporaryItems",
                                           ".MobileBackups", ".PKInstallSandboxManager", ".PKInstallSandboxManager-SystemSoftware",
                                           ".HFS+ Private Directory Data\r", ".journal", ".journal_info_block", ".vol",
                                           "$RECYCLE.BIN", "System Volume Information", ".apdisk", ".VolumeIcon.icns", ".com.apple.timemachine.donotpresent"]

    /// FreeFileSync's own files: each drive has its own, so they are never part of a backup.
    static func isSyncFile(_ name: String) -> Bool {
        name.hasPrefix(".sync.ffs_") || name.hasPrefix("sync.ffs_") || name.hasSuffix(".ffs_tmp")
    }

    static let libraryExtensions: Set<String> = ["photoslibrary", "photolibrary", "aplibrary", "lrdata", "lrlibrary", "fcpbundle", "imovielibrary"]
    static let originalFolders: Set<String> = ["originals", "masters", "original media"]
    /// Library folders that never hold originals: skipped at once.
    static let regenerable: Set<String> = ["resources", "database", "private", "scopes", "caches", "cache", "thumbnails", "previews",
                                           "render files", "transcoded media", "analysis files", "proxy media", "peaks", "modelresources"]

    /// List every file under `mount`. `progress(files, bytes, folder)` is called every 2,000 files.
    static func scan(mount: String, shouldStop: () -> Bool, progress: (Int, Int64, String) -> Void)
        -> (files: [FileEntry], skipped: Skipped, errors: [String], folders: Int, stopped: Bool, unwalked: [String], damaged: [String], libraries: [String]) {
        var out: [FileEntry] = []
        var skipped = Skipped()
        var errors: [String] = []
        var folders = 0, unwalked: [String] = []      // unwalked: folders skipped whole
        var libraries: [String] = []                  // application libraries found
        var walked = [""], given: [String: Int] = [:]  // folders walked, and how many items the enumerator gave for each
        // The enumerator reports fully resolved paths (e.g. /private/var/… for /var/…): use realpath for the prefix.
        let real = realpath(mount, nil).map { p -> String in defer { free(p) }; return String(cString: p) } ?? mount
        let root = URL(fileURLWithPath: real, isDirectory: true)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [], errorHandler: { url, _ in
            if errors.count < 200 { errors.append(String(url.path.dropFirst(prefix.count))) }
            return true
        }) else { return ([], skipped, ["Cannot list \(mount)"], 0, false, [], [], []) }
        var bytes: Int64 = 0, n = 0
        for case let url as URL in e {
            if n % 512 == 0 && shouldStop() { return (out, skipped, errors, folders, true, unwalked, [], []) }
            let rel = String(url.path.dropFirst(prefix.count))
            let parts = rel.split(separator: "/", omittingEmptySubsequences: true)
            guard let name = parts.last.map(String.init) else { continue }
            let v = try? url.resourceValues(forKeys: Set(keys))
            let size = Int64(v?.fileSize ?? 0)
            let isDir = v?.isDirectory == true
            given[parts.dropLast().joined(separator: "/"), default: 0] += 1
            if isDir { walked.append(rel) }
            if v?.isSymbolicLink == true { skipped.links.add(0); continue }
            // System folders: one item each, not walked.
            if isDir && parts.count == 1 && systemNames.contains(name) { e.skipDescendants(); skipped.system.add(0); unwalked.append(rel); continue }
            // System files: counted, not listed. Other hidden files are listed.
            if !isDir {
                var bucket: WritableKeyPath<Skipped, Tally>?
                if parts.count == 1 && systemNames.contains(name) { bucket = \.system }
                else if name == ".DS_Store" { bucket = \.dsStore }
                else if name.hasPrefix("._") { bucket = \.appleDouble }
                else if isSyncFile(name) { bucket = \.otherHidden }
                if let b = bucket { skipped[keyPath: b].add(size); continue }
            }
            // Inside an application library: only the originals.
            if let li = parts.firstIndex(where: { p in p.lastIndex(of: ".").map { Self.libraryExtensions.contains(p[p.index(after: $0)...].lowercased()) } ?? false }) {
                let inside = parts[(li + 1)...].map { $0.lowercased() }
                let isPreviews = parts[li].lowercased().hasSuffix(".lrdata")
                func other(_ s: Int64) { var t = skipped.libraryOther ?? Tally(); t.add(s); skipped.libraryOther = t }
                if isDir {
                    if inside.isEmpty {                                   // the library itself
                        libraries.append(rel)
                        if isPreviews { e.skipDescendants(); other(0); unwalked.append(rel) } else { folders += 1 }
                        continue
                    }
                    if inside.contains(where: Self.originalFolders.contains) { folders += 1; continue }
                    // Not (yet) in originals: skip known regenerable folders and anything deeper than two levels.
                    if Self.regenerable.contains(inside.last!) || inside.last!.hasPrefix(".") || inside.count >= 3 { e.skipDescendants(); other(0); unwalked.append(rel); continue }
                    folders += 1; continue
                }
                if isPreviews || !inside.dropLast().contains(where: Self.originalFolders.contains) { other(size); continue }
            } else if isDir { folders += 1; continue }
            let mtime = Int64(v?.contentModificationDate?.timeIntervalSince1970 ?? 0)
            out.append(FileEntry(path: rel.precomposedStringWithCanonicalMapping, size: size, mtime: mtime))
            bytes += size; n += 1
            if n % 2000 == 0 { progress(n, bytes, parts.dropLast().joined(separator: "/")) }
        }
        let left = Set(unwalked)
        var damaged: [String] = []
        for (i, dir) in walked.enumerated() where !left.contains(dir) {
            if i % 256 == 0 && shouldStop() { return (out, skipped, errors, folders, true, unwalked, [], []) }
            damaged += unreadable(in: prefix + dir, given: given[dir] ?? 0).map { dir.isEmpty ? $0 : dir + "/" + $0 }
        }
        // A drive unplugged meanwhile is not a damaged one.
        if access(prefix, F_OK) != 0 { damaged = [] }
        out.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        return (out, skipped, errors, folders, false, unwalked, damaged.sorted(), libraries)
    }

    /// Names in a folder whose file record cannot be read. The enumerator leaves them out without an error, so a damaged
    /// filesystem looks like deleted files. Looked for only when the folder has more names than the enumerator gave.
    private static func unreadable(in dir: String, given: Int) -> [String] {
        func names() -> [String] {
            guard let d = opendir(dir) else { return [] }       // already among the errors
            defer { closedir(d) }
            var out: [String] = []
            while let e = readdir(d) {
                let n = withUnsafePointer(to: &e.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: Int(e.pointee.d_namlen) + 1) { String(cString: $0) } }
                if n != "." && n != ".." { out.append(n) }
            }
            return out
        }
        func fails(_ n: String) -> Bool { var s = stat(); return lstat(dir + "/" + n, &s) != 0 }
        let all = names()
        guard all.count > given else { return [] }
        let bad = all.filter(fails)
        if bad.isEmpty { return [] }
        // Deleted during the scan: the name is gone too when asked again.
        let still = Set(names())
        return bad.filter { still.contains($0) && fails($0) }
    }

    // MARK: TSV

    static func escape(_ s: String) -> String {
        guard s.contains(where: { $0 == "\\" || $0 == "\t" || $0 == "\n" || $0 == "\r" }) else { return s }
        return s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\t", with: "\\t")
            .replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\r", with: "\\r")
    }
    static func unescape(_ s: Substring) -> String {
        guard s.contains("\\") else { return String(s) }
        var out = "", it = s.makeIterator()
        while let c = it.next() {
            if c == "\\", let n = it.next() { out.append(n == "t" ? "\t" : n == "n" ? "\n" : n == "r" ? "\r" : n) } else { out.append(c) }
        }
        return out
    }

    static func lines(_ files: [FileEntry]) -> String {
        var s = "path\tsize\tmtime\n"
        s.reserveCapacity(files.count * 100)
        for f in files { s += "\(escape(f.path))\t\(f.size)\t\(f.mtime)\n" }
        return s
    }

    static func parse(_ text: String) -> [FileEntry] {
        var out: [FileEntry] = []
        for line in text.split(separator: "\n").dropFirst() {
            let c = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard c.count >= 3 else { continue }
            out.append(FileEntry(path: unescape(c[0]), size: Int64(c[1]) ?? 0, mtime: Int64(c[2]) ?? 0))
        }
        return out
    }
}

// MARK: - Folder tree (built from the file list, cached)

final class FolderTree {
    struct Folder {
        var files = 0
        var bytes: Int64 = 0
        var newest: Int64 = 0
        var kinds: [String: Int64] = [:]       // bytes per kind
        var subfolders: Set<String> = []
        var direct: [Int] = []                 // indices of files directly inside
    }
    let files: [FileEntry]
    var folders: [String: Folder] = ["": Folder()]

    init(_ files: [FileEntry]) {
        self.files = files
        for (i, f) in files.enumerated() {
            let kind = Kind.of(f.path)
            var parent = ""
            let comps = f.path.split(separator: "/")
            for (depth, c) in comps.enumerated() {
                let isFile = depth == comps.count - 1
                var node = folders[parent] ?? Folder()
                node.files += 1; node.bytes += f.size; node.newest = max(node.newest, f.mtime)
                node.kinds[kind, default: 0] += f.size
                if isFile { node.direct.append(i) } else { node.subfolders.insert(String(c)) }
                folders[parent] = node
                if isFile { break }
                parent = parent.isEmpty ? String(c) : parent + "/" + c
            }
        }
    }
}

// MARK: - Storage in data/

extension Database {
    private var filesDir: URL { dir.appendingPathComponent("files") }
    private var scansDir: URL { dir.appendingPathComponent("scans") }
    static let splitAbove = 50_000_000       // bytes; GitHub refuses files over 100 MB

    /// Where a volume's list lives: one file, or a folder of parts (one per top-level folder).
    func fileListURLs(_ uuid: String) -> [URL] {
        let single = filesDir.appendingPathComponent("\(uuid).tsv")
        if FileManager.default.fileExists(atPath: single.path) { return [single] }
        let dir = filesDir.appendingPathComponent(uuid)
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "tsv" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Last-modified time of the stored list (cache key).
    func fileListStamp(_ uuid: String) -> Date? {
        fileListURLs(uuid).compactMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date }.max()
    }

    func fileList(_ uuid: String) -> [FileEntry]? {
        let urls = fileListURLs(uuid)
        guard !urls.isEmpty else { return nil }
        var all: [FileEntry] = []
        for u in urls { if let t = try? String(contentsOf: u, encoding: .utf8) { all += Scanner.parse(t) } }
        return all.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
    }

    func saveFileList(_ uuid: String, _ files: [FileEntry]) throws {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        try fm.createDirectory(at: filesDir, withIntermediateDirectories: true)
        let single = filesDir.appendingPathComponent("\(uuid).tsv"), dir = filesDir.appendingPathComponent(uuid)
        let text = Scanner.lines(files)
        try? fm.removeItem(at: single); try? fm.removeItem(at: dir)
        if text.utf8.count <= Self.splitAbove {
            try Data(text.utf8).write(to: single, options: .atomic)
            return
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var groups: [String: [FileEntry]] = [:]
        for f in files {
            let top = f.path.contains("/") ? String(f.path.split(separator: "/")[0]) : "_root"
            groups[top, default: []].append(f)
        }
        for (top, list) in groups {
            let safe = String(top.map { $0.isLetter || $0.isNumber || "-_ .".contains($0) ? $0 : "_" })
            try Data(Scanner.lines(list).utf8).write(to: dir.appendingPathComponent("\(safe).tsv"), options: .atomic)
        }
    }

    func scans(_ uuid: String) -> [ScanRecord] {
        guard let text = try? String(contentsOf: scansDir.appendingPathComponent("\(uuid).jsonl"), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSON.decoder.decode(ScanRecord.self, from: Data($0.utf8)) }
    }

    func addScan(_ uuid: String, _ r: ScanRecord) throws {
        lock.lock(); defer { lock.unlock() }
        try FileManager.default.createDirectory(at: scansDir, withIntermediateDirectories: true)
        var line = try JSON.encoder(pretty: false).encode(r); line.append(0x0A)
        let url = scansDir.appendingPathComponent("\(uuid).jsonl")
        try appendLine(line, to: url)
    }

    func forgetContent(_ uuid: String) {
        try? FileManager.default.removeItem(at: filesDir.appendingPathComponent("\(uuid).tsv"))
        try? FileManager.default.removeItem(at: filesDir.appendingPathComponent(uuid))
        try? FileManager.default.removeItem(at: scansDir.appendingPathComponent("\(uuid).jsonl"))
        forgetLibraries(uuid)
    }

    /// data/settings.json — `show_first`: top-level folders listed first (default ["PHOTOS"]).
    struct Settings: Codable { var showFirst: [String] }
    func settings() -> Settings {
        (try? Data(contentsOf: dir.appendingPathComponent("settings.json"))).flatMap { try? JSON.decoder.decode(Settings.self, from: $0) }
            ?? Settings(showFirst: ["PHOTOS"])
    }
}

/// Differences between two sorted file lists.
func compareLists(_ old: [FileEntry], _ new: [FileEntry]) -> (added: ChangeSet, removed: ChangeSet, modified: ChangeSet) {
    var a = ChangeSet(), r = ChangeSet(), m = ChangeSet()
    func note(_ c: inout ChangeSet, _ f: FileEntry) { c.files += 1; c.bytes += f.size; if c.examples.count < 200 { c.examples.append(f.path) } }
    var i = 0, j = 0
    while i < old.count || j < new.count {
        if j >= new.count || (i < old.count && old[i].path.utf8.lexicographicallyPrecedes(new[j].path.utf8)) { note(&r, old[i]); i += 1 }
        else if i >= old.count || new[j].path.utf8.lexicographicallyPrecedes(old[i].path.utf8) { note(&a, new[j]); j += 1 }
        else {
            if old[i].size != new[j].size || old[i].mtime != new[j].mtime { note(&m, new[j]) }
            i += 1; j += 1
        }
    }
    return (a, r, m)
}
