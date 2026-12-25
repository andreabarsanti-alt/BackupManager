import Foundation

/// Space used on a volume that its file list does not show: Trashes (one per account; Finder shows only your own),
/// system folders, previews inside libraries, folders that cannot be opened. After a scan, when much more is used than
/// listed, what the scan did not walk is measured (names and sizes only) and kept with the scan.

struct UnlistedPlace: Codable {
    var kind: String           // trash | system | library
    var name: String           // ".Trashes/501", ".DocumentRevisions-V100", or the library's path
    var files: Int
    var bytes: Int64           // space on disk
    var unreadable: Int        // folders that could not be opened: their content is not counted
}

/// What the drive pages show: the last complete scan against the space used.
struct SpaceCheck: Encodable {
    var used: Int64
    var listed: Int64
    var gap: Int64             // used, not listed
    var large: Bool            // worth a look: see `Space.large`
    var places: [UnlistedPlace]?   // nil: not measured (older scan, or no large gap)
    var unexplained: Int64?    // gap − places
}

enum Space {
    /// A gap to look into: over 10 GB and over 5 % of the space used.
    static func large(_ gap: Int64, used: Int64) -> Bool { gap > 10_000_000_000 && Double(gap) > Double(used) * 0.05 }

    /// Space used by this volume alone (APFS volumes in one container share their free space); else total − free.
    static func used(_ mount: String) -> Int64? {
        var attrs = attrlist()
        attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrs.volattr = 0x8000_0000 | 0x0080_0000      // ATTR_VOL_INFO | ATTR_VOL_SPACEUSED
        var raw = [UInt8](repeating: 0, count: 64)
        if getattrlist(mount, &attrs, &raw, raw.count, 0) == 0 {
            let (length, value) = raw.withUnsafeBytes { ($0.loadUnaligned(as: UInt32.self), $0.loadUnaligned(fromByteOffset: 4, as: Int64.self)) }
            if length >= 12, value > 0 { return value }
        }
        var s = statfs()
        guard statfs(mount, &s) == 0 else { return nil }
        return Int64(s.f_blocks - s.f_bfree) * Int64(s.f_bsize)
    }

    /// Measure the folders a scan did not walk (`skipped`: paths from the volume's root), largest first. Nil when stopped.
    static func measure(_ root: String, _ skipped: [String], shouldStop: () -> Bool, progress: (Int, String) -> Void) -> [UnlistedPlace]? {
        var places: [String: UnlistedPlace] = [:], seen = 0
        for rel in skipped {
            // Trashes one by one: each account has its own. Listing them all needs Full Disk Access; else the usual numbers are tried.
            var dirs = [rel]
            if rel == ".Trashes" {
                let listed = try? FileManager.default.contentsOfDirectory(atPath: root + "/" + rel)
                let names: [String] = listed ?? (["99"] + (500...520).map(String.init)).filter { access(root + "/.Trashes/" + $0, F_OK) == 0 }
                dirs = names.filter { !$0.hasPrefix(".") }.map { rel + "/" + $0 }
            }
            for dir in dirs {
                let comps = dir.split(separator: "/").map(String.init)
                let library = comps.firstIndex { c in c.lastIndex(of: ".").map { Scanner.libraryExtensions.contains(c[c.index(after: $0)...].lowercased()) } ?? false }
                let kind = rel == ".Trashes" ? "trash" : library != nil ? "library" : "system"
                let name = library.map { comps[...$0].joined(separator: "/") } ?? dir
                var p = places[name] ?? UnlistedPlace(kind: kind, name: name, files: 0, bytes: 0, unreadable: 0)
                let path = strdup(root + "/" + dir)
                defer { free(path) }
                var argv: [UnsafeMutablePointer<CChar>?] = [path, nil]
                guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { p.unreadable += 1; places[name] = p; continue }
                defer { fts_close(fts) }
                while let e = fts_read(fts) {
                    switch Int32(e.pointee.fts_info) {
                    case FTS_F: p.files += 1; p.bytes += Int64(e.pointee.fts_statp.pointee.st_blocks) * 512
                    case FTS_DNR, FTS_ERR, FTS_NS: p.unreadable += 1
                    default: break
                    }
                    seen += 1
                    if seen % 5000 == 0 { if shouldStop() { return nil }; progress(seen, name) }
                }
                places[name] = p
            }
        }
        return places.values.filter { $0.bytes > 0 || $0.unreadable > 0 }.sorted { ($0.bytes, $1.name) > ($1.bytes, $0.name) }
    }

    /// `scan`: the volume's last complete scan; `used`: for scans that did not record it, from the drive's last reading.
    static func check(_ scan: ScanRecord?, used reading: Int64?, places measured: [UnlistedPlace]? = nil) -> SpaceCheck? {
        guard let s = scan, let used = s.usedBytes ?? reading, used > 0 else { return nil }
        let gap = max(0, used - s.bytes), places = measured ?? s.unlisted
        return SpaceCheck(used: used, listed: s.bytes, gap: gap, large: large(gap, used: used), places: places,
                          unexplained: places.map { max(0, gap - $0.reduce(0) { $0 + $1.bytes }) })
    }
}
