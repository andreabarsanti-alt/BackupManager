import Foundation

/// What application libraries (Photos, Lightroom previews, Final Cut…) hold besides the originals a scan lists: databases,
/// edited versions, previews. Counted after each scan, so that a copy that has every original but not the rest of a library
/// is not taken for complete. Kept apart from the scan, which is saved first: measuring a large library can take minutes.
///
///   data/libraries/<volume UUID>.jsonl      one line per measurement

struct LibraryTotal: Codable {
    var name: String           // path from the volume root, Unicode NFC
    var files: Int             // files that are not in the scan's list
    var bytes: Int64           // their size (not the space on disk, which depends on the filesystem)
    var diskBytes: Int64
    var unreadable: Int        // folders or files that could not be read: not counted
    var cache: Tally? = nil    // of these files, those the app makes again (`Libraries.isCache`); nil: measured before 1.8.1
}

struct LibraryRecord: Codable {
    var scannedAt: String      // the scan it completes
    var at: String
    var libraries: [LibraryTotal]
    var unlisted: [UnlistedPlace]?   // where the space not listed is, when it is much (Space.swift)
}

struct LibraryDiff: Codable {
    var name: String
    var primary: LibraryTotal
    var copy: LibraryTotal?    // nil: not on the copy
    var state: String          // same | incomplete (fewer files on the copy) | differs | unreadable | cache (only what the app makes again differs)
    var missing: Tally? = nil  // incomplete: how much less the copy has, caches left out
}

enum Libraries {
    /// Lightroom's previews (smart ones too) and helper files: Lightroom makes them again, so a copy does not need them.
    static func isDisposable(_ library: String) -> Bool {
        let n = library.lowercased()
        return n.hasSuffix("previews.lrdata") || n.hasSuffix("helper.lrdata")
    }

    /// Folders inside a library (path from it, lowercase) that hold only what the app makes again from the originals. Not
    /// among them: databases, edited versions (Photos' resources/renders, the Previews of iPhoto and Aperture), exports,
    /// and Final Cut's transcoded media: a proxy may be kept on purpose instead of a 4K original (see Caches.swift).
    static func isCache(_ inside: String, of library: String) -> Bool {
        let last = inside.split(separator: "/").last.map(String.init) ?? ""
        switch (library as NSString).pathExtension.lowercased() {
        case "photoslibrary": return inside == "resources/derivatives" || inside == "resources/caches"
        case "fcpbundle", "imovielibrary": return ["render files", "analysis files"].contains(last)
        default: return false
        }
    }

    /// Count what the scan did not list in each library. `unwalked`: the folders the scan skipped whole. Nil when stopped.
    static func measure(_ root: String, _ libraries: [String], unwalked: [String], shouldStop: () -> Bool,
                        progress: (Int, String) -> Void) -> [LibraryTotal]? {
        let skipped = Set(unwalked.map(\.precomposedStringWithCanonicalMapping))
        let base = root.hasSuffix("/") ? root : root + "/"
        var out: [LibraryTotal] = [], seen = 0
        for lib in libraries {
            if shouldStop() { return nil }
            var t = LibraryTotal(name: lib.precomposedStringWithCanonicalMapping, files: 0, bytes: 0, diskBytes: 0, unreadable: 0)
            let path = strdup(base + lib)
            defer { free(path) }
            var argv: [UnsafeMutablePointer<CChar>?] = [path, nil]
            guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { t.unreadable += 1; out.append(t); continue }
            defer { fts_close(fts) }
            var inside: Int16?          // depth of the skipped folder being walked: everything below it is unlisted
            var cache = Tally(), caching: Int16?        // depth of the cache folder being walked
            while let e = fts_read(fts) {
                let level = e.pointee.fts_level
                switch Int32(e.pointee.fts_info) {
                case FTS_D:
                    let rel = inside == nil || caching == nil
                        ? String(String(cString: e.pointee.fts_path).dropFirst(base.count)).precomposedStringWithCanonicalMapping : ""
                    if caching == nil, level > 0, isCache(rel.dropFirst(t.name.count + 1).lowercased(), of: t.name) { caching = level }
                    if inside == nil {
                        if skipped.contains(rel) { inside = level }
                        // Originals are in the scan's list, except in a folder it skipped (resources/derivatives/masters).
                        else if level > 0, Scanner.originalFolders.contains(name(e).lowercased()) { fts_set(fts, e, FTS_SKIP) }
                    }
                case FTS_DP:
                    if inside == level { inside = nil }
                    if caching == level { caching = nil }
                case FTS_F:
                    let n = name(e)
                    if n != ".DS_Store", !n.hasPrefix("._"), !Scanner.isSyncFile(n) {
                        t.files += 1; t.bytes += Int64(e.pointee.fts_statp.pointee.st_size)
                        t.diskBytes += Int64(e.pointee.fts_statp.pointee.st_blocks) * 512
                        if caching != nil { cache.add(Int64(e.pointee.fts_statp.pointee.st_size)) }
                    }
                case FTS_DNR, FTS_ERR, FTS_NS: t.unreadable += 1
                default: break
                }
                seen += 1
                if seen % 500 == 0 { if shouldStop() { return nil }; progress(seen, t.name) }
            }
            t.cache = cache
            out.append(t)
        }
        return out
    }

    private static func name(_ e: UnsafeMutablePointer<FTSENT>) -> String {
        String(cString: e.pointee.fts_path).split(separator: "/").last.map(String.init) ?? ""
    }

    /// Each library of the primary against the copy's: at the same path, else the only one with the same name elsewhere.
    /// What the app makes again never makes a copy incomplete or different; in older measurements it is not known apart.
    static func compare(_ p: [LibraryTotal], _ c: [LibraryTotal]) -> [LibraryDiff] {
        func last(_ s: String) -> Substring { s.split(separator: "/").last ?? "" }
        let there = Dictionary(c.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a }), here = Set(p.map(\.name))
        let moved = Dictionary(grouping: c.filter { !here.contains($0.name) }, by: { last($0.name) })
        let rivals = Dictionary(grouping: p.filter { there[$0.name] == nil }, by: { last($0.name) })
        return p.map { a in
            let k = last(a.name)
            let b = there[a.name] ?? (moved[k]?.count == 1 && rivals[k]?.count == 1 ? moved[k]![0] : nil)
            let equal = b.map { $0.files == a.files && $0.bytes == a.bytes && $0.unreadable == 0 && a.unreadable == 0 } ?? false
            if equal || isDisposable(a.name) { return LibraryDiff(name: a.name, primary: a, copy: b, state: equal ? "same" : "cache") }
            // Without the caches, when both sides (or the only one) have them apart.
            let apart = a.cache != nil && (b == nil || b?.cache != nil)
            func needed(_ t: LibraryTotal) -> (files: Int, bytes: Int64) {
                apart ? (t.files - (t.cache?.files ?? 0), t.bytes - (t.cache?.bytes ?? 0)) : (t.files, t.bytes)
            }
            let x = needed(a), y = b.map(needed) ?? (files: 0, bytes: 0)
            let state: String
            if let b {
                if b.unreadable > 0 || a.unreadable > 0 { state = y.files < x.files && b.unreadable == 0 ? "incomplete" : "unreadable" }
                else { state = y.files < x.files ? "incomplete" : y == x ? "cache" : "differs" }
            } else { state = "incomplete" }
            return LibraryDiff(name: a.name, primary: a, copy: b, state: state,
                               missing: state == "incomplete" ? Tally(files: x.files - y.files, bytes: max(0, x.bytes - y.bytes)) : nil)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

extension Database {
    private func librariesFile(_ uuid: String) -> URL { dir.appendingPathComponent("libraries/\(uuid).jsonl") }

    /// The measurement of the volume's last complete scan; nil when that scan has none (older one, stopped, or still running).
    func libraries(_ uuid: String, scan: ScanRecord?) -> LibraryRecord? {
        guard let scan, let text = try? String(contentsOf: librariesFile(uuid), encoding: .utf8) else { return nil }
        return text.split(separator: "\n").compactMap { try? JSON.decoder.decode(LibraryRecord.self, from: Data($0.utf8)) }
            .last { $0.scannedAt == scan.scannedAt }
    }

    func addLibraries(_ uuid: String, _ r: LibraryRecord) throws {
        lock.lock(); defer { lock.unlock() }
        let url = librariesFile(uuid)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var line = try JSON.encoder(pretty: false).encode(r); line.append(0x0A)
        try appendLine(line, to: url)
    }

    func forgetLibraries(_ uuid: String) { try? FileManager.default.removeItem(at: librariesFile(uuid)) }

    /// Changes when a scan or a measurement is recorded (cache key).
    func scanStamp(_ uuid: String) -> String {
        ["scans", "libraries"].map { d in
            let a = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("\(d)/\(uuid).jsonl").path)
            return "\((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)/\(a?[.size] as? Int ?? 0)"
        }.joined(separator: "/")
    }
}
