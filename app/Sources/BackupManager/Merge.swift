import Foundation

/// Combines this folder's data with the data repository's when both changed the same files (two Macs, or two
/// accounts, recorded the same drive before syncing). Sync never does this by itself: the user starts it with
/// Merge, after Sync has stopped on a conflict. Nothing is lost:
///
///   *.jsonl (readings, scans, checks)   every line from both sides, once, in time order
///   *.json (disks, volumes, backups…)   record by record and field by field: a change made on one side only
///                                       is kept; a time both changed takes the later one; any other value both
///                                       changed keeps this Mac's and is listed in the report
///   files/<volume>…tsv                  the list from the side whose last scan of the volume is newer; when only
///                                       single files were updated since the same scan, both sides' changes
///   checksums/<volume>.tsv              every path from both sides, the more recently checked row
///
/// Any other file in conflict stops the merge, and the folder is left as it was.
enum DataMerge {
    struct Sides {
        let base: String?, ours: String?, theirs: String?
        /// A file at our or their commit (HEAD / MERGE_HEAD), for decisions that depend on another file.
        let other: (_ theirs: Bool, _ path: String) -> String?
    }

    /// The merged text of one conflicted file (nil: the file is removed), plus notes for the report.
    static func merge(_ path: String, _ s: Sides, notes: inout [String]) throws -> String? {
        let name = (path as NSString).lastPathComponent
        let parts = path.split(separator: "/").map(String.init)
        if path.hasSuffix(".jsonl") { return lines(s) }
        if path.hasSuffix(".json") { return try json(path, s, notes: &notes) }
        if path.hasSuffix(".tsv"), parts.count >= 3, parts[0] == "data", parts[1] == "files" {
            let uuid = (parts[2] as NSString).deletingPathExtension
            let ours = lastScan(s.other(false, "data/scans/\(uuid).jsonl")), theirs = lastScan(s.other(true, "data/scans/\(uuid).jsonl"))
            if ours == theirs, !ours.isEmpty, let o = s.ours, let t = s.theirs, let b = s.base {
                notes.append("\(name): both Macs' file changes since the same scan")
                return fileLists(base: b, ours: o, theirs: t)
            }
            let newer = lastScan(s.other(true, "data/scans/\(uuid).jsonl")) > lastScan(s.other(false, "data/scans/\(uuid).jsonl"))
            notes.append("\(name): the file list of the \(newer ? "newer scan from GitHub" : "newer scan on this Mac")")
            return newer ? s.theirs : s.ours
        }
        if path.hasSuffix(".tsv"), parts.count == 3, parts[0] == "data", parts[1] == "checksums" { return checksums(s) }
        // A move: its files are fixed when it starts (a side that left some out has fewer); what the check read, as for checksums.
        if path.hasSuffix(".tsv"), parts.count == 4, parts[0] == "data", parts[1] == "moves" {
            guard let o = s.ours, let t = s.theirs else { return nil }
            if name == "files.tsv" { return o.utf8.count <= t.utf8.count ? o : t }
            return checksums(s)
        }
        throw AppError("\(path): don't know how to combine this file.")
    }

    // MARK: JSONL

    private static let timeKeys = ["read_at", "scanned_at", "started_at", "finished_at", "at"]

    private static func time(_ line: Substring) -> String {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return "" }
        for k in timeKeys { if let t = o[k] as? String { return t } }
        return ""
    }

    /// Every line from both sides once, in time order (lines without a time keep their place at the start).
    /// A side that removed the file (a forgotten disk) loses to the side that added lines to it.
    static func lines(_ s: Sides) -> String? {
        if s.ours == nil && s.theirs == nil { return nil }
        var seen = Set<Substring>(), all: [(Int, String, Substring)] = []
        for text in [s.ours, s.theirs] {
            for l in (text ?? "").split(separator: "\n", omittingEmptySubsequences: true) where seen.insert(l).inserted {
                all.append((all.count, time(l), l))
            }
        }
        all.sort { ($0.1, $0.0) < ($1.1, $1.0) }
        return all.map { String($0.2) + "\n" }.joined()
    }

    /// The last full scan (records of single files updated don't count).
    private static func lastScan(_ text: String?) -> String {
        (text ?? "").split(separator: "\n").filter { !$0.contains("\"status\":\"update\"") }.map(time).max() ?? ""
    }

    /// Line by line: a file only one side changed (or added, or removed) is as that side has it; both: this Mac's.
    static func fileLists(base: String, ours: String, theirs: String) -> String {
        func index(_ t: String) -> [Substring: Substring] {
            Dictionary(t.split(separator: "\n").dropFirst().map { ($0.prefix { $0 != "\t" }, $0) }, uniquingKeysWith: { a, _ in a })
        }
        let b = index(base), o = index(ours), t = index(theirs)
        var out = o
        for k in Set(b.keys).union(t.keys) where t[k] != b[k] && o[k] == b[k] { out[k] = t[k] }
        let rows = out.values.map { (Scanner.unescape($0.prefix { $0 != "\t" }), $0) }.sorted { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
        return "path\tsize\tmtime\n" + rows.map { String($0.1) + "\n" }.joined()
    }

    // MARK: JSON

    private static func parse(_ text: String?, _ path: String) throws -> Any? {
        guard let text else { return nil }
        do { return try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) }
        catch { throw AppError("\(path) can't be read as JSON.") }
    }

    static func json(_ path: String, _ s: Sides, notes: inout [String]) throws -> String? {
        let b = try parse(s.base, path), o = try parse(s.ours, path), t = try parse(s.theirs, path)
        let name = (path as NSString).lastPathComponent
        guard let m = value(b, o, t, at: name, notes: &notes) else { return nil }
        // Written like the app writes it (JSONEncoder, keys in its order), so the diff shows only what changed.
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var d = try e.encode(AnyJSON(m))
        d.append(0x0A)
        return String(decoding: d, as: UTF8.self)
    }

    private static func same(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (x?, y?): return (x as AnyObject).isEqual(y)
        default: return false
        }
    }

    private static func isTime(_ key: String) -> Bool {
        key.hasSuffix("_at") || key.hasSuffix("_read") || key.hasSuffix("_seen") || key.hasPrefix("last_") || key == "added" || key == "created"
    }

    /// Three-way merge of one value. nil means absent.
    private static func value(_ b: Any?, _ o: Any?, _ t: Any?, at path: String, notes: inout [String]) -> Any? {
        if same(o, t) { return o }
        if same(o, b) { return t }               // only GitHub's side changed it
        if same(t, b) { return o }               // only this Mac changed it
        // Both changed it.
        if let od = o as? [String: Any], let td = t as? [String: Any] {
            let bd = b as? [String: Any] ?? [:]
            var out: [String: Any] = [:]
            for k in Set(od.keys).union(td.keys) {
                if let v = value(bd[k], od[k], td[k], at: path + " › " + k, notes: &notes) { out[k] = v }
            }
            return out
        }
        if o == nil || t == nil {                // removed on one side, changed on the other: keep it
            notes.append("\(path): removed on one side but changed on the other; kept")
            return o ?? t
        }
        let key = path.components(separatedBy: " › ").last ?? path
        if isTime(key), let os = o as? String, let ts = t as? String { return max(os, ts) }
        notes.append("\(path): changed on both sides; kept this Mac's value")
        return o
    }

    /// A JSONSerialization value, encodable with JSONEncoder.
    struct AnyJSON: Encodable {
        let v: Any
        init(_ v: Any) { self.v = v }
        struct Key: CodingKey {
            var stringValue: String; var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }
        func encode(to encoder: Encoder) throws {
            switch v {
            case let d as [String: Any]:
                var c = encoder.container(keyedBy: Key.self)
                for (k, x) in d { try c.encode(AnyJSON(x), forKey: Key(stringValue: k)) }
            case let a as [Any]:
                var c = encoder.unkeyedContainer()
                for x in a { try c.encode(AnyJSON(x)) }
            case let s as String:
                var c = encoder.singleValueContainer(); try c.encode(s)
            case let n as NSNumber:
                var c = encoder.singleValueContainer()
                if CFGetTypeID(n) == CFBooleanGetTypeID() { try c.encode(n.boolValue) }
                else if CFNumberIsFloatType(n) { try c.encode(n.doubleValue) }
                else { try c.encode(n.int64Value) }
            default:
                var c = encoder.singleValueContainer(); try c.encodeNil()
            }
        }
    }

    // MARK: Checksums

    static func checksums(_ s: Sides) -> String? {
        if s.ours == nil && s.theirs == nil { return nil }
        var header = "path\tsize\tmtime\tsha256\tchecked"
        var rows: [String: [Substring]] = [:]
        for text in [s.ours, s.theirs] {
            for (i, l) in (text ?? "").split(separator: "\n").enumerated() {
                if i == 0 && l.hasPrefix("path\t") { header = String(l); continue }
                let f = l.split(separator: "\t", omittingEmptySubsequences: false)
                guard let p = f.first else { continue }
                let key = String(p)
                if let have = rows[key], (Double(have.last ?? "") ?? 0) >= (Double(f.last ?? "") ?? 0) { continue }
                rows[key] = f
            }
        }
        return ([header] + rows.keys.sorted().map { rows[$0]!.joined(separator: "\t") }).joined(separator: "\n") + "\n"
    }
}

extension Git {
    /// A file's content at a revision or merge stage (":2:path"); nil when it isn't there. Without stderr.
    func show(_ spec: String) -> String? {
        guard let r = try? runCommand(Self.exe, ["-c", "safe.directory=\(root.path)", "show", spec], cwd: root, stderr: false),
              r.status == 0 else { return nil }
        return r.output
    }

    /// Replace this folder's data with the data repository's, dropping this Mac's commits that were never
    /// pushed (and any uncommitted change). They are kept under refs/backup/ so they can be brought back
    /// with git; the report names the ref.
    func restoreFromRemote() throws -> String {
        guard isRepo else { throw AppError("The data folder is not a git repository.") }
        let one = DataLock.of(root, "backupmanager-sync"); one.lock(); defer { one.unlock() }
        let l = DataLock.of(root); l.lock(); defer { l.unlock() }
        recover()
        commitData("Update drive data")          // so uncommitted changes are in the backup too
        _ = try run("fetch", "-q")
        try checkFormat()
        let ahead = Int((try run("rev-list", "--count", "@{u}..HEAD")).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        var kept = ""
        if ahead > 0 {
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
            let ref = "refs/backup/\(DataRepo.branch)-\(stamp)"
            _ = try run("update-ref", ref, "HEAD")
            kept = " This Mac's \(ahead) unsynced change\(ahead == 1 ? " was" : "s were") dropped; git keeps \(ahead == 1 ? "it" : "them") as \(ref)."
        }
        _ = try run("reset", "-q", "--hard", "@{u}")
        return "The data now matches GitHub." + kept
    }

    /// Merge the data repository's branch into this folder, combining files both sides changed (DataMerge),
    /// then push. Started by the user after Sync stopped on a conflict. If anything can't be combined, the
    /// merge is undone and nothing changes locally.
    func mergeRemote() throws -> String {
        guard isRepo else { throw AppError("The data folder is not a git repository.") }
        let one = DataLock.of(root, "backupmanager-sync"); one.lock(); defer { one.unlock() }
        let l = DataLock.of(root); l.lock(); defer { l.unlock() }
        recover()
        commitData("Update drive data")
        _ = try run("fetch", "-q")
        try checkFormat()
        let behind = Int((try run("rev-list", "--count", "HEAD..@{u}")).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        if behind == 0 { _ = try run("push", "-q"); return "Nothing to merge: GitHub had nothing new. Pushed." }
        let ok = (try? run("merge", "--no-edit", "-q", "--no-ff", "-m", "Merge drive data from GitHub", "@{u}")) != nil
        var notes: [String] = []
        if !ok {
            do {
                let files = try run("diff", "--name-only", "--diff-filter=U").split(separator: "\n").map(String.init)
                guard !files.isEmpty else { throw AppError("git could not start the merge.") }
                for f in files {
                    let s = DataMerge.Sides(base: show(":1:\(f)"), ours: show(":2:\(f)"), theirs: show(":3:\(f)"),
                                            other: { theirs, p in self.show("\(theirs ? "MERGE_HEAD" : "HEAD"):\(p)") })
                    let url = root.appendingPathComponent(f)
                    if let text = try DataMerge.merge(f, s, notes: &notes) {
                        try Data(text.utf8).write(to: url, options: .atomic)
                        _ = try run("add", "--", f)
                    } else {
                        _ = try run("rm", "-q", "--ignore-unmatch", "--", f)
                    }
                }
                let msg = "Merge drive data from GitHub: combined " + files.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
                _ = try run("commit", "-q", "-m", msg)
            } catch {
                _ = try? run("merge", "--abort")
                throw AppError("Merge stopped, nothing was changed locally:\n\(error.localizedDescription)")
            }
        }
        _ = try run("push", "-q")
        return (["Merged \(behind) change\(behind == 1 ? "" : "s") from GitHub and pushed."] + notes).joined(separator: "\n")
    }
}
