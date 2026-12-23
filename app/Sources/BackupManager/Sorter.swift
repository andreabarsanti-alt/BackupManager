import Foundation

/// Finds each file's place in the Super drive from its path, name and date alone (no file is opened):
/// its type, then the first rule that fits, then the rule's fields. Things that belong together stay together:
/// covers and booklets with their album, everything in a book's folder with the book, sidecars with their photo,
/// a Final Cut or iMovie library whole.

/// Dates taken, read from PhotoCatalog's data when it is beside this app's data folder (optional).
final class TakenDates {
    private var byPath: [Int: Int32] = [:]       // hash of the path (on its volume, or absolute on a Mac) → year * 100 + month
    var isEmpty: Bool { byPath.isEmpty }

    static func files(beside root: URL) -> [URL] {
        let dir = root.deletingLastPathComponent().appendingPathComponent("PhotoCatalogs/photos")
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "jsonl" }.sorted { $0.path < $1.path }
    }
    static func stamp(beside root: URL) -> String {
        files(beside: root).map { f in
            let d = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return "\(d?.timeIntervalSince1970 ?? 0)"
        }.joined(separator: ",")
    }

    init(beside root: URL) {
        let files = TakenDates.files(beside: root)
        guard !files.isEmpty else { return }
        // Where each source is: its photos' paths may be relative to it.
        var base: [String: String] = [:]
        let sources = files[0].deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("sources.jsonl")
        for line in ((try? String(contentsOf: sources, encoding: .utf8)) ?? "").split(separator: "\n") {
            if let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let id = o["id"] as? String { base[id] = o["path"] as? String }
        }
        var parts = [[(Int, Int32)]](repeating: [], count: files.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: files.count) { i in
            guard let data = try? Data(contentsOf: files[i], options: .mappedIfSafe) else { return }
            let root = base[files[i].deletingPathExtension().lastPathComponent]
            var out: [(Int, Int32)] = []
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                var at = 0
                while at < raw.count {
                    let end = memchr(raw.baseAddress! + at, 10, raw.count - at).map { raw.baseAddress!.distance(to: $0) } ?? raw.count
                    let line = UnsafeRawBufferPointer(rebasing: raw[at..<end]); at = end + 1
                    guard let taken = TakenDates.value("\"taken\":\"", in: line), taken.count >= 7,
                          let y = Int32(taken.prefix(4)), let m = Int32(taken.dropFirst(5).prefix(2)), Sorter.plausible(Int(y)), (1...12).contains(m),
                          let key = TakenDates.value("\"file\":\"", in: line) ?? TakenDates.value("\"key\":\"", in: line) else { continue }
                    let full = key.hasPrefix("/") ? key : (root ?? "") + "/" + key
                    out.append((TakenDates.key(full), y * 100 + m))
                }
            }
            lock.lock(); parts[i] = out; lock.unlock()
        }
        byPath.reserveCapacity(parts.reduce(0) { $0 + $1.count })
        for p in parts { for (k, v) in p { byPath[k] = v } }
    }

    /// A string value of a one-line JSON record.
    private static func value(_ name: StaticString, in line: UnsafeRawBufferPointer) -> String? {
        guard let hit = memmem(line.baseAddress!, line.count, name.utf8Start, name.utf8CodeUnitCount) else { return nil }
        let from = line.baseAddress!.distance(to: hit) + name.utf8CodeUnitCount
        var to = from, escaped = false
        while to < line.count, line[to] != 34 { if line[to] == 92 { escaped = true; to += 1 }; to += 1 }
        guard to <= line.count else { return nil }
        let s = String(decoding: line[from..<to], as: UTF8.self)
        return escaped ? (try? JSONSerialization.jsonObject(with: Data("[\"\(s)\"]".utf8)) as? [String])?.first : s
    }

    /// A path on a drive counts from the top of the drive, so the same file on the drive's copy is found too.
    private static func key(_ full: String) -> Int {
        var p = Substring(full)
        if p.hasPrefix("/Volumes/"), let s = p.dropFirst(9).firstIndex(of: "/") { p = p[p.index(after: s)...] }
        return String(p).precomposedStringWithCanonicalMapping.hashValue
    }
    func find(_ path: String) -> Int32? { byPath[path.hashValue] }
}

final class Sorter {
    static func plausible(_ year: Int) -> Bool { year >= 1990 && year <= Calendar.current.component(.year, from: Date()) + 1 }

    // MARK: Types

    static let kinds: [String: String] = {
        var m = Kind.map.filter { ["image", "raw", "video", "audio"].contains($0.value) }.mapValues { $0 == "image" || $0 == "raw" ? "photo" : $0 }
        for e in ["raw", "gpr", "hif", "insp"] { m[e] = "photo" }
        for e in ["dff", "dsf", "ape", "opus", "m4b", "mid", "midi"] { m[e] = "audio" }
        for e in ["vob", "webm", "flv", "ts", "insv", "360"] { m[e] = "video" }
        for e in ["epub", "mobi", "azw", "azw3", "lit", "djvu", "fb2", "cbr", "cbz", "opf"] { m[e] = "book" }
        for e in ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "rtf", "pages", "numbers", "key", "md", "odt", "ods", "odp", "csv", "mscz"] { m[e] = "document" }
        for e in ["xmp", "thm", "aae", "lrv", "dop", "pp3"] { m[e] = "sidecar" }
        for e in ["cue", "accurip", "m3u", "m3u8", "log", "lrc", "nfo"] { m[e] = "albumfile" }
        for e in ["srt", "sub"] { m[e] = "subtitle" }
        return m
    }()
    private static let bookFolders: Set<String> = ["books", "ebooks", "ebook", "libri", "biblioteca di calibre", "calibre library", "calibre"]
    private static let artFolders: Set<String> = ["artwork", "art", "scans", "scan", "covers", "cover", "booklet"]

    // MARK: Folder names

    /// Folders that say nothing about what is in them.
    private static let plain: Set<String> = ["photos", "photo", "foto", "fotos", "pictures", "immagini", "images", "iphotos", "picture", "originals", "originali",
        "masters", "documenti", "documents", "desktop", "scrivania", "downloads", "download", "movies", "filmati", "video", "videos", "dcim", "jpg", "jpeg", "raw",
        "tif", "tiff", "dng", "cr2", "nef", "heic", "png", "export", "exports", "esportate", "edit", "edited", "selected", "selezione", "print", "web",
        "lightroom", "lightroomcloud", "lightroom cc", "macphotolib", "misc", "varie", "backup", "bckp", "gopro", "camera", "camera roll", "rullino",
        "lossy", "hdr", "flickr", "exlightroom", "archivio", "archive", "others", "altro", "altre", "original media", "transcoded", "whatsapp", "users", "volumes", "untitled folder", "loose ends", "music", "musica"]
    private static let device = try! NSRegularExpression(pattern: #"^(\d{3}[a-z_0-9]{5}|photo_dir.*|(iphone|ipad|hero\d|gopro|canon|nikon|sony|samsung|galaxy|android|dji)\b.*|(iphone|ipad)_.*|sd\d*|card ?\d*|[0-9a-f]|\d{1,3})$"#, options: .caseInsensitive)
    private static func matches(_ r: NSRegularExpression, _ s: String) -> NSTextCheckingResult? { r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) }

    /// A date at the start of a folder name, and the text after it: "2014_06", "2023-Q2", "20131225", "2025-06-06 Concert".
    private static let dated = try! NSRegularExpression(pattern: #"^\s*((?:19|20)\d\d)(?:[-_. ]?(?:(Q[1-4])|(0[1-9]|1[0-2])(?:[-_. ]?(?:0[1-9]|[12]\d|3[01]))?)(?!\d))?(?!\d)[-_. ]*(.*)$"#, options: .caseInsensitive)
    private static let monthOnly = try! NSRegularExpression(pattern: #"^(0[1-9]|1[0-2])(?:[-_](?:0[1-9]|[12]\d|3[01]))?$"#)
    private static let inName = try! NSRegularExpression(pattern: #"(?<!\d)((?:19|20)\d\d)[-_.]?(0[1-9]|1[0-2])[-_.]?(?:0[1-9]|[12]\d|3[01])(?!\d)"#)
    private static func group(_ m: NSTextCheckingResult, _ i: Int, _ s: String) -> String? { Range(m.range(at: i), in: s).map { String(s[$0]) } }

    static func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

    // MARK: Rules, ready to use

    private enum Pattern { case words(String), glob(NSRegularExpression), ext(String) }
    private struct Rule { var type: String; var patterns: [Pattern]; var parts: [String]; var dated: Bool }
    private let rules: [Rule]

    init(_ rules: [LayoutRule]) {
        self.rules = rules.map { r in
            let ps = r.match.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { p -> Pattern in
                let f = Sorter.fold(p)
                if f.hasPrefix("*."), !f.dropFirst(2).contains("*") { return .ext(String(f.dropFirst(2))) }
                if f.contains("*") {
                    let re = "^" + f.split(separator: "*", omittingEmptySubsequences: false).map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: ".*") + "$"
                    return .glob(try! NSRegularExpression(pattern: re))
                }
                return .words(f)
            }
            return Rule(type: r.type, patterns: ps, parts: r.to.split(separator: "/").map(String.init), dated: r.to.contains("{year}") || r.to.contains("{month}"))
        }
    }

    /// Index of the folder a rule's match names; -1 when the rule fits whatever the folder; nil when it does not fit.
    private func fits(_ r: Rule, type: String, ext: String, folded: [String]) -> Int? {
        guard r.type == "any" || r.type == type else { return nil }
        if r.patterns.isEmpty { return -1 }
        for p in r.patterns {
            switch p {
            case .ext(let e): if e == ext { return -1 }
            case .glob(let g): if let i = folded.firstIndex(where: { Sorter.matches(g, $0) != nil }) { return i }
            case .words(let w): if let i = folded.firstIndex(where: { Sorter.hasWords($0, w) }) { return i }
            }
        }
        return nil
    }
    private static func hasWords(_ s: String, _ w: String) -> Bool {
        var from = s.startIndex
        while let r = s.range(of: w, range: from..<s.endIndex) {
            let before = r.lowerBound == s.startIndex || !s[s.index(before: r.lowerBound)].isLetterOrDigit
            let after = r.upperBound == s.endIndex || !s[r.upperBound].isLetterOrDigit
            if before && after { return true }
            from = s.index(after: r.lowerBound)
        }
        return false
    }

    // MARK: One folder

    private final class Folder {
        let comps: [String], folded: [String]
        var count: [String: Int] = [:]                // files directly in it, by kind
        var places: [String: Place] = [:]             // by type and extension
        lazy var date: (year: Int, month: Int?, quarter: Int?)? = Sorter.date(comps)
        lazy var event: String? = Sorter.event(comps, folded)
        init(_ path: Substring) {
            comps = path.split(separator: "/").map(String.init); folded = comps.map(Sorter.fold)
        }
        var main: String { count.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? "" }
    }
    private final class Place {
        let dated: Bool, make: (Int, Int?) -> String
        var made: [Int: String] = [:]
        init(dated: Bool, make: @escaping (Int, Int?) -> String) { self.dated = dated; self.make = make }
        func at(_ y: Int, _ m: Int?) -> String {
            let k = y * 100 + (m ?? 0)
            if let s = made[k] { return s }
            let s = make(y, m); made[k] = s; return s
        }
    }

    /// The date in the folder names: the deepest year, and the month beside or below it.
    private static func date(_ comps: [String]) -> (Int, Int?, Int?)? {
        var out: (Int, Int?, Int?)?
        for c in comps {
            if let m = matches(dated, c), let y = group(m, 1, c).flatMap({ Int($0) }), plausible(y) {
                let mo = group(m, 3, c).flatMap { Int($0) }, q = group(m, 2, c).flatMap { Int($0.dropFirst()) }
                if mo == nil, q == nil, out?.0 == y { continue }      // 2017-05/2017: keep the month
                out = (y, mo, q)
            } else if let o = out, o.1 == nil, let m = matches(monthOnly, c), let mo = group(m, 1, c).flatMap({ Int($0) }) { out = (o.0, mo, o.2) }
        }
        return out
    }

    /// The name of what the photos are about: the first telling folder under the last date, else under a folder such as Photos.
    private static func event(_ comps: [String], _ folded: [String]) -> String? {
        var after: String?, before: String?, started = false
        for (i, c) in comps.enumerated() {
            if folded[i].hasSuffix("library") || folded[i].hasSuffix("bundle") { break }
            if let m = matches(dated, c) {
                started = true; after = nil
                let text = (group(m, 4, c) ?? "").trimmingCharacters(in: .whitespaces)
                if text.count > 2, !plain.contains(fold(text)) { after = text }
            } else if matches(monthOnly, c) != nil { started = true }
            else if plain.contains(folded[i]) || matches(device, c) != nil { if after == nil && before == nil { started = true } }
            else if started {
                if after == nil, comps[..<i].contains(where: { matches(dated, $0) != nil }) { after = c }
                else if before == nil { before = c }
            }
        }
        return (after ?? before)?.trimmingCharacters(in: .whitespaces)
    }

    // MARK: Music and books

    private static let discs = try! NSRegularExpression(pattern: #"^(cd|disc|disk|disco|side|lato)[ _-]*\w{1,2}$"#, options: .caseInsensitive)
    private static let yearFirst = try! NSRegularExpression(pattern: #"^[\[(]?((?:19|20)\d\d)[\])]?[ .-]+(.+)$"#)
    private static let brackets = try! NSRegularExpression(pattern: #"\s*[\[{][^\]}]*[\]}]"#)
    private static let calibreId = try! NSRegularExpression(pattern: #"\s*\(\d+\)$"#)
    private static let musicFolders: Set<String> = ["music", "musica", "lossless", "itunes", "itunes music", "itunes media", "vinylrip", "digitalhd", "hd",
        "record collection", "selected", "flac", "mp3", "aac", "alac", "albums", "album", "classica", "jazz", "rock", "blues", "pop"]
    private static let noAuthor: Set<String> = ["sconosciuto", "unknown", "administrator", "aa.vv.", "aa.vv_", "user", "computer", "admin"]
    private var artists: [String: String] = [:]      // folded → name, from Artist/Album folders

    private static let numbered = try! NSRegularExpression(pattern: #"^musi(c|ca)[ _-]?\d+$"#)
    private static func isMusic(_ folded: String) -> Bool { musicFolders.contains(folded) || matches(numbered, folded) != nil }
    /// "R.E.M_" and "R.E.M." are one artist: "_" stands for a character a drive could not hold.
    private static func artistKey(_ s: String) -> String { fold(s).replacingOccurrences(of: "_", with: ".") }

    private static func strip(_ r: NSRegularExpression, _ s: String) -> String {
        let out = r.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "").trimmingCharacters(in: .whitespaces)
        return out.isEmpty ? s : out
    }
    /// The folders below the last one that only says "music", without disc and artwork folders.
    private static func musicPath(_ f: Folder) -> [String] {
        let root = f.folded.lastIndex { isMusic($0) } ?? (f.comps.isEmpty ? -1 : 0)
        var rest = Array(f.comps[(root + 1)...])
        while let l = rest.last, rest.count > 1, matches(discs, l) != nil || artFolders.contains(fold(l)) { rest.removeLast() }
        return rest
    }
    private func music(_ f: Folder) -> (artist: String?, album: String?) {
        let rest = Sorter.musicPath(f).map { Sorter.strip(Sorter.brackets, $0) }, raw = Sorter.musicPath(f)
        guard let last = rest.last else { return (nil, nil) }
        var year: String?, name = last
        if let m = Sorter.matches(Sorter.yearFirst, raw.last!) {
            year = Sorter.group(m, 1, raw.last!)
            name = Sorter.strip(Sorter.brackets, Sorter.group(m, 2, raw.last!) ?? last)
        }
        func album(_ s: String) -> String { year.map { s.contains($0) ? s : "\(s) (\($0))" } ?? s }
        let parts = name.components(separatedBy: " - ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // Bruce Springsteen - Tracks/CD 1 of 4/…: the first folder is already artist and album.
        let first = rest[0].components(separatedBy: " - ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if rest.count >= 2, first.count >= 2 {
            if let a = artists[Sorter.artistKey(first[0])] { return (a, first.dropFirst().joined(separator: " - ")) }
            if let a = artists[Sorter.artistKey(first.last!)] { return (a, first.dropLast().joined(separator: " - ")) }
        }
        if rest.count >= 2 { return (artists[Sorter.artistKey(rest[0])] ?? rest[0], album(name)) }
        if raw.last!.hasPrefix("["), year != nil, parts.count >= 2 {      // [1969] - Abbey Road - The Beatles
            return (artists[Sorter.artistKey(parts.last!)] ?? parts.last!, album(parts.dropLast().joined(separator: " - ")))
        }
        if let a = artists[Sorter.artistKey(name)] { return (a, nil) }
        if parts.count >= 2 {                                              // two names: only when one is a known artist
            if let a = artists[Sorter.artistKey(parts[0])] { return (a, album(parts.dropFirst().joined(separator: " - "))) }
            if let a = artists[Sorter.artistKey(parts.last!)] { return (a, album(parts.dropLast().joined(separator: " - "))) }
        }
        return (nil, album(name))
    }
    private func book(_ f: Folder) -> (author: String?, title: String?) {
        if let c = f.folded.firstIndex(where: { $0.contains("calibre") }), f.comps.count > c + 1 {
            let author = f.comps[c + 1]
            return (Sorter.noAuthor.contains(f.folded[c + 1]) ? nil : author, f.comps.count > c + 2 ? Sorter.strip(Sorter.calibreId, f.comps[c + 2]) : nil)
        }
        let root = f.folded.lastIndex { Sorter.bookFolders.contains($0) || $0 == "allbooks" } ?? -1
        return (nil, f.comps.count > root + 1 ? f.comps[root + 1] : nil)
    }

    // MARK: Sorting a volume

    /// The type of a file, from its extension and its folder.
    private func type(ext: String, _ f: Folder, folder: (Substring) -> Folder?, path: Substring) -> String {
        if f.folded.contains(where: { $0.hasSuffix(".fcpbundle") || $0.hasSuffix(".imovielibrary") }) { return "project" }
        let k = Sorter.kinds[ext] ?? "other"
        if k == "video" { return k }
        if k == "book" { return k }
        if f.folded.contains(where: { Sorter.bookFolders.contains($0) }), k != "audio" { return "book" }
        // Artwork folders belong to the album above them.
        var home = f
        if let l = f.folded.last, Sorter.artFolders.contains(l), f.count["audio"] == nil, let s = path.lastIndex(of: "/"), let up = folder(path[..<s]) { home = up }
        let main = home.main
        if main == "audio", k != "audio" { return "audio" }
        if main == "book", k == "photo" || k == "document" { return "book" }
        switch k {
        case "photo": return (home.count["audio"] ?? 0) >= (f.count["photo"] ?? 0) ? "audio" : "photo"
        case "audio": return main == "photo" && ext == "wav" ? "photo" : "audio"           // a camera's voice note
        case "sidecar": return main == "video" ? "video" : "photo"
        case "albumfile": return (home.count["audio"] ?? 0) > 0 ? "audio" : "other"
        case "subtitle": return (home.count["video"] ?? 0) > 0 ? "video" : "other"
        default: return k
        }
    }

    private func place(_ type: String, ext: String, _ f: Folder) -> Place {
        for r in rules {
            guard let at = fits(r, type: type, ext: ext, folded: f.folded) else { continue }
            var known: [String: String] = [:]
            func set(_ k: String, _ v: String?) { if let v, !v.isEmpty { known[k] = v } }
            let used = Set(r.parts.joined().split(separator: "{").compactMap { $0.contains("}") ? String($0.prefix { $0 != "}" }) : nil })
            if used.contains("artist") || used.contains("album") { let m = music(f); set("artist", m.artist ?? "Unknown artist"); set("album", m.album) }
            if used.contains("author") || used.contains("title") { let b = book(f); set("author", b.author ?? "Unknown author"); set("title", b.title) }
            if used.contains("event") { set("event", f.event) }
            set("path", f.comps.joined(separator: "/"))
            set("folder", at >= 0 ? f.comps[at...].joined(separator: "/") : f.comps.last)
            set("inside", at >= 0 ? f.comps[(at + 1)...].joined(separator: "/") : nil)
            if let i = f.folded.firstIndex(where: { $0.hasSuffix(".fcpbundle") || $0.hasSuffix(".imovielibrary") || $0.hasSuffix("library") }) {
                set("library", f.comps[i...].joined(separator: "/"))
            }
            let parts = r.parts
            return Place(dated: r.dated) { y, m in
                var v = known
                v["year"] = y > 0 ? String(y) : "No date"
                if y > 0, let m { v["month"] = String(format: "%04d-%02d", y, m) }
                return parts.compactMap { part -> String? in
                    var s = part
                    for f in used where s.contains("{\(f)}") {
                        guard let x = v[f] else { return nil }          // an unknown field: no such level
                        s = s.replacingOccurrences(of: "{\(f)}", with: x)
                    }
                    return s
                }.joined(separator: "/")
            }
        }
        let p = (["Other"] + f.comps).joined(separator: "/")
        return Place(dated: false) { _, _ in p }
    }

    private static func ext(_ name: Substring) -> String {
        guard let d = name.lastIndex(of: "."), d != name.startIndex else { return "" }
        return name[name.index(after: d)...].lowercased()
    }
    private static func split(_ p: String) -> (parent: Substring, name: Substring) {
        guard let s = p.utf8.lastIndex(of: 47) else { return ("", p[...]) }
        return (p[..<s], p[p.index(after: s)...])
    }
    /// A photo's name without its extensions, with its folder: how a sidecar finds its photo (IMG_1.AAE, IMG_1.CR2.xmp).
    private static func stem(_ parent: Substring, _ name: Substring) -> Int {
        var h = Hasher(); h.combine(parent); h.combine(name.prefix { $0 != "." }.lowercased()); return h.finalize()
    }
    private static func identity(_ f: FileEntry, _ name: Substring) -> Int {
        var h = Hasher(); h.combine(name); h.combine(f.size); h.combine(f.mtime); return h.finalize()
    }

    /// The Super drive folder of every file. `lists`: per volume its files (a Mac folder's start with its name) and,
    /// for a Mac folder, where it is.
    func sort(_ lists: [(files: [FileEntry], macRoot: String?)], taken: TakenDates) -> [[String]] {
        let n = lists.count
        // 1. Each volume's folders and what they hold; the dates PhotoCatalog knows, for every copy of the file.
        var folders = [[Substring: Folder]](repeating: [:], count: n), found = [[Int: Int32]](repeating: [:], count: n)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: n) { v in
            var fs: [Substring: Folder] = [:], dates: [Int: Int32] = [:]
            var last: (path: Substring, folder: Folder)?
            for f in lists[v].files {
                let (parent, name) = Sorter.split(f.path)
                let folder: Folder
                if let l = last, l.path == parent { folder = l.folder }
                else { folder = fs[parent] ?? Folder(parent); fs[parent] = folder; last = (parent, folder) }
                let k = Sorter.kinds[Sorter.ext(name)] ?? "other"
                folder.count[k, default: 0] += 1
                if k == "photo" || k == "video", !taken.isEmpty {
                    let path = lists[v].macRoot.map { $0 + f.path[(f.path.firstIndex(of: "/") ?? f.path.endIndex)...] } ?? f.path
                    if let t = taken.find(path) { dates[Sorter.identity(f, name)] = t }
                }
            }
            lock.lock(); folders[v] = fs; found[v] = dates; lock.unlock()
        }
        var known: [Int: Int32] = [:]
        for d in found { known.merge(d) { a, b in min(a, b) } }
        // 2. Artists, from folders in the form Artist/Album.
        artists = [:]
        for fs in folders {
            for f in fs.values where (f.count["audio"] ?? 0) > 0 && f.main == "audio" && f.folded.contains(where: { Sorter.isMusic($0) }) {
                let rest = Sorter.musicPath(f)
                guard rest.count >= 2 else { continue }
                let name = Sorter.strip(Sorter.brackets, rest[0]), k = Sorter.artistKey(name)
                artists[k] = min(artists[k] ?? name, name)
            }
        }
        // 3. Every file's place.
        var out = [[String]](repeating: [], count: n)
        DispatchQueue.concurrentPerform(iterations: n) { v in
            let fs = folders[v]
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .current
            var places: [String] = []; places.reserveCapacity(lists[v].files.count)
            var dayCache: [Int64: (Int, Int)] = [:]
            func fileDate(_ t: Int64) -> (Int, Int) {
                let day = t / 86400
                if let d = dayCache[day] { return d }
                let c = calendar.dateComponents([.year, .month], from: Date(timeIntervalSince1970: TimeInterval(t)))
                let d = (c.year ?? 0, c.month ?? 0); dayCache[day] = d; return d
            }
            func date(_ f: FileEntry, _ name: Substring, _ folder: Folder) -> (Int, Int?) {
                if let t = known[Sorter.identity(f, name)] { return (Int(t) / 100, Int(t) % 100) }
                let (y, m) = fileDate(f.mtime)
                var named: (Int, Int)?
                let s = String(name)
                if s.utf8.count >= 12, let r = Sorter.matches(Sorter.inName, s), let ny = Sorter.group(r, 1, s).flatMap({ Int($0) }),
                   let nm = Sorter.group(r, 2, s).flatMap({ Int($0) }), Sorter.plausible(ny) { named = (ny, nm) }
                if let d = folder.date {
                    if let mo = d.month { return (d.year, mo) }
                    if let x = named, x.0 == d.year { return (x.0, x.1) }
                    // Only a year (or a quarter) in the folder: the file's month, when it fits.
                    return (d.year, y == d.year && (d.quarter == nil || (m - 1) / 3 + 1 == d.quarter) ? m : nil)
                }
                if let x = named { return (x.0, x.1) }
                return Sorter.plausible(y) ? (y, m) : (0, nil)
            }
            // Sidecars take their photo's date.
            var photoDate: [Int: (Int, Int?)] = [:]
            for f in lists[v].files {
                let (parent, name) = Sorter.split(f.path)
                guard let folder = fs[parent], folder.count["sidecar"] != nil, Sorter.kinds[Sorter.ext(name)] == "photo" || Sorter.kinds[Sorter.ext(name)] == "video" else { continue }
                photoDate[Sorter.stem(parent, name)] = date(f, name, folder)
            }
            for f in lists[v].files {
                let (parent, name) = Sorter.split(f.path)
                let folder = fs[parent]!, ext = Sorter.ext(name)
                let p: Place
                if let c = folder.places[ext] { p = c }
                else {
                    p = self.place(self.type(ext: ext, folder, folder: { fs[$0] }, path: parent), ext: ext, folder)
                    folder.places[ext] = p
                }
                guard p.dated else { places.append(p.at(0, nil)); continue }
                let d = (Sorter.kinds[ext] == "sidecar" ? photoDate[Sorter.stem(parent, name)] : nil) ?? date(f, name, folder)
                places.append(p.at(d.0, d.1))
            }
            lock.lock(); out[v] = places; lock.unlock()
        }
        return out
    }
}

private extension Character { var isLetterOrDigit: Bool { isLetter || isNumber } }
