import Foundation

/// The Super drive's structure (data/layout.json): by content type, then a structure per type. A view: nothing on
/// the drives changes.
///   rules    an ordered list; the first that fits a file says where it goes, with fields such as {artist} or {year}
///   moves    exceptions: a Super drive folder shown somewhere else (or under another name)
///   folders  folders you made yourself, also when empty
/// How a file's type and fields are found: `Sorter` (Sorter.swift).

struct LayoutRule: Codable, Equatable {
    var type: String          // audio | book | photo | video | project | document | other | any
    var match: String         // "" = every file of the type; else words or patterns for a folder name, separated by ";"
                              // ("*" = anything; "*.gpx" = files with that extension)
    var to: String            // e.g. "Photos/{year}/{month}/{event}"; a level whose field is unknown is left out
}

struct LayoutMove: Codable, Equatable {
    var from: String          // folder as the rules make it
    var to: String            // where it is shown
}

struct Layout: Codable {
    var folders: [String] = []
    var moves: [LayoutMove]? = nil
    var rules: [LayoutRule]? = nil      // nil = the standard ones

    static let types = ["audio", "book", "photo", "video", "project", "document", "other"]
    static let fields: Set<String> = ["year", "month", "event", "artist", "album", "author", "title", "library", "path", "folder", "inside"]

    static let standard: [LayoutRule] = [
        LayoutRule(type: "audio", match: "Voice Memos; Memo vocali; Voice Memo", to: "Audio/Voice Memos/{year}"),
        LayoutRule(type: "audio", match: "Aebersold; English File; Course; Courses; Corso; Corsi", to: "Audio/Courses/{folder}"),
        LayoutRule(type: "audio", match: "Audiobooks; Audiobook; Audiolibri; Libro Parlato; Podcast; Podcasts; Radio Hour; *& Radio", to: "Audio/Audiobooks & Radio/{folder}"),
        LayoutRule(type: "audio", match: "*_Masters; Multitrack; Multitracks; Stems", to: "Audio/Recordings/{folder}"),
        LayoutRule(type: "audio", match: "", to: "Audio/Music/{artist}/{album}"),
        LayoutRule(type: "book", match: "Lonely Planet; Travel Guides; Guide turistiche", to: "Books/Guides/{folder}"),
        LayoutRule(type: "book", match: "Sheet Music; Spartiti; Scores", to: "Books/Sheet Music/{inside}"),
        LayoutRule(type: "book", match: "", to: "Books/Books/{author}/{title}"),
        LayoutRule(type: "photo", match: "", to: "Photos/{year}/{month}/{event}"),
        LayoutRule(type: "video", match: "Film; Films; Serie TV; TV Series; TV Shows; Cartoni", to: "Videos/Films & Series/{inside}"),
        LayoutRule(type: "video", match: "", to: "Videos/Home/{year}/{month}/{event}"),
        LayoutRule(type: "project", match: "", to: "Videos/Projects/{library}"),
        LayoutRule(type: "document", match: "", to: "Documents/{path}"),
        LayoutRule(type: "any", match: "", to: "Other/{path}"),
    ]
    var activeRules: [LayoutRule] { rules ?? Layout.standard }

    /// Check and tidy rules typed by the user. Files no rule fits still go to Other.
    static func checked(_ given: [LayoutRule]) throws -> [LayoutRule] {
        guard !given.isEmpty else { throw AppError("Keep at least one rule.") }
        return try given.enumerated().map { i, r in
            let n = "Rule \(i + 1): "
            guard r.type == "any" || types.contains(r.type) else { throw AppError(n + "unknown type \(r.type).") }
            let to = LayoutEdit.clean(r.to)
            guard let first = to.split(separator: "/").first, !first.contains("{") else { throw AppError(n + "start with a folder name, e.g. Photos/{year}.") }
            var rest = Substring(to)
            while let a = rest.firstIndex(of: "{") {
                guard let b = rest[a...].firstIndex(of: "}") else { throw AppError(n + "a { is not closed.") }
                let f = String(rest[rest.index(after: a)..<b])
                guard fields.contains(f) else { throw AppError(n + "unknown field {\(f)}. Use \(fields.sorted().map { "{\($0)}" }.joined(separator: " ")).") }
                rest = rest[rest.index(after: b)...]
            }
            return LayoutRule(type: r.type, match: r.match.trimmingCharacters(in: .whitespaces), to: to)
        }
    }
}

extension Database {
    private var layoutFile: URL { dir.appendingPathComponent("layout.json") }

    func layout() -> Layout {
        (try? Data(contentsOf: layoutFile)).flatMap { try? JSON.decoder.decode(Layout.self, from: $0) } ?? Layout()
    }

    func saveLayout(_ l: Layout) throws {
        lock.lock(); defer { lock.unlock() }
        var l = l
        l.folders = Array(Set(l.folders.filter { !$0.isEmpty })).sorted()
        l.moves = l.moves.flatMap { $0.isEmpty ? nil : $0.sorted { $0.from < $1.from } }
        if l.rules == Layout.standard { l.rules = nil }
        try writeJSON(l, layoutFile)
    }

    func layoutStamp() -> Double {
        ((try? FileManager.default.attributesOfItem(atPath: layoutFile.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
    }
}

/// Where the moves show a folder made by the rules: the move of the longest matching path wins.
struct Mover {
    private let to: [String: String]
    init(_ moves: [LayoutMove]) { to = Dictionary(moves.map { ($0.from, $0.to) }, uniquingKeysWith: { _, b in b }) }
    func map(_ folder: String) -> String {
        guard !to.isEmpty else { return folder }
        var p = folder
        while !p.isEmpty {
            if let t = to[p] { return LayoutEdit.rebase(folder, from: p, to: t) }
            p = p.lastIndex(of: "/").map { String(p[..<$0]) } ?? ""
        }
        return folder
    }
}

enum LayoutEdit {
    static func clean(_ p: String) -> String {
        p.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "/")
    }
    static func under(_ p: String, _ folder: String) -> Bool { p == folder || p.hasPrefix(folder + "/") }
    static func rebase(_ p: String, from: String, to: String) -> String {
        p == from ? to : (to.isEmpty ? "" : to + "/") + p.dropFirst(from.count + 1)
    }

    /// Show `path` (as it appears now) at `to`. `made`: every folder the rules make.
    static func relocate(_ l: inout Layout, _ path: String, to: String, made: Set<String>) throws {
        let old = Mover(l.moves ?? [])
        // The folders the rules make that appear at `path` now: itself, or what an earlier move brought there.
        var origins = made.contains(path) && old.map(path) == path ? [path] : []
        for m in l.moves ?? [] where path != m.to && under(path, m.to) {
            let o = rebase(path, from: m.to, to: m.from)
            if made.contains(o), old.map(o) == path { origins.append(o) }
        }
        let inside = (l.moves ?? []).filter { under($0.to, path) }
        guard !origins.isEmpty || !inside.isEmpty || l.folders.contains(where: { under($0, path) }) else { throw AppError("Folder not found: \(path)") }
        var moves = l.moves ?? []
        for i in moves.indices where under(moves[i].to, path) { moves[i].to = rebase(moves[i].to, from: path, to: to) }
        for o in origins { moves.removeAll { $0.from == o }; moves.append(LayoutMove(from: o, to: to)) }
        l.folders = l.folders.map { under($0, path) ? rebase($0, from: path, to: to) : $0 }
        l.moves = pruned(moves)
    }

    /// Without the moves that change nothing.
    static func pruned(_ moves: [LayoutMove]) -> [LayoutMove] {
        var out = moves
        for m in moves where Mover(out.filter { $0 != m }).map(m.from) == m.to { out.removeAll { $0 == m } }
        return out
    }

    /// Apply one edit; returns a short description for the commit message.
    static func apply(_ l: inout Layout, op: String, _ b: [String: Any], made: Set<String>) throws -> String {
        let path = clean(b["path"] as? String ?? "")
        switch op {
        case "mkdir":
            guard !path.isEmpty else { throw AppError("Enter a name.") }
            l.folders.append(path)
            return "new folder \(path)"
        case "rename", "move", "merge":
            // move: into `to`, keeping its name; merge: its contents straight into `to`; rename: same place, new name.
            guard !path.isEmpty else { throw AppError("Choose a folder.") }
            let comps = path.split(separator: "/").map(String.init), dest = clean(b["to"] as? String ?? "")
            let to: String
            if op == "rename" {
                let n = (b["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
                guard !n.isEmpty, !n.contains("/") else { throw AppError("Enter a name without slashes.") }
                to = (comps.dropLast() + [n]).joined(separator: "/")
            } else {
                guard op == "move" || !dest.isEmpty else { throw AppError("Choose the folder to merge into.") }
                to = op == "merge" ? dest : dest.isEmpty ? comps.last! : dest + "/" + comps.last!
            }
            guard to != path else { return "no change" }
            guard !under(to, path) else { throw AppError("A folder cannot go inside itself.") }
            try relocate(&l, path, to: to, made: made)
            return "\(op) \(path) → \(to)"
        case "rmdir":
            guard l.folders.contains(path) else { throw AppError("Only folders you made can be deleted.") }
            let back = (l.moves ?? []).filter { under($0.to, path) }.count
            l.folders.removeAll { under($0, path) }
            l.moves?.removeAll { under($0.to, path) }
            return "delete folder \(path)" + (back > 0 ? " (\(back) moved folder\(back == 1 ? "" : "s") back in place)" : "")
        case "unmove":
            let from = b["from"] as? String ?? ""
            guard l.moves?.contains(where: { $0.from == from }) == true else { throw AppError("That folder is already back in place.") }
            l.moves?.removeAll { $0.from == from }
            return "\(from) back in place"
        case "clear":
            let n = l.moves?.count ?? 0
            l.moves = nil; l.folders = []
            return "all \(n) moved folders back in place"
        case "rules":
            // null = the standard rules.
            if let given = try rules(b) { l.rules = try Layout.checked(given); return "rules changed" }
            l.rules = nil
            return "standard rules"
        case "batch":
            let ops = b["ops"] as? [[String: Any]] ?? []
            guard !ops.isEmpty else { throw AppError("No changes to apply.") }
            var done: [String] = []
            for o in ops { done.append(try apply(&l, op: o["op"] as? String ?? "", o, made: made)) }
            return done.count == 1 ? done[0] : "\(done.count) changes: " + done.prefix(4).joined(separator: "; ") + (done.count > 4 ? "; …" : "")
        default:
            throw AppError("Unknown layout change \(op).")
        }
    }

    /// The rules in a request; nil when it asks for the standard ones.
    static func rules(_ b: [String: Any]) throws -> [LayoutRule]? {
        guard let list = b["rules"] as? [[String: Any]] else { return nil }
        return list.map { LayoutRule(type: $0["type"] as? String ?? "", match: $0["match"] as? String ?? "", to: $0["to"] as? String ?? "") }
    }
}
