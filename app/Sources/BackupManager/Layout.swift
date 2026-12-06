import Foundation

/// The Super drive's own folder structure (data/layout.json), independent of the drives.
/// Your folders, plus placements: a physical folder (path on any volume, or on one volume only) shown
/// inside one of your folders, or merged into it. The most specific placement wins. With no placements
/// the Super drive is the plain merge by path; with placements, whatever is not placed is under "Unsorted".
/// Nothing on the drives changes: this is a view.

struct Placement: Codable, Equatable {
    var id: String
    var source: String        // physical folder path (as in the file lists; Mac folders start with their name);
                              // "" with a volume = the loose files at the top of that volume
    var volume: String?       // only this volume (UUID or Mac folder id); nil = any volume with this path
    var target: String        // one of your folders ("" = top level)
    var merge: Bool           // true: the folder's contents go straight into target; false: target/<folder name>
    var name: String? = nil   // folder name shown when not merged (default: the source folder's name)
}

struct Layout: Codable {
    var folders: [String] = []          // your folders (paths), including empty ones
    var placements: [Placement] = []
    var autoFolders: [String]? = nil    // folders created only because something was placed there:
                                        // removed again when their last placement is removed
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
        let auto = Set(l.autoFolders ?? []).intersection(l.folders)
        l.autoFolders = auto.isEmpty ? nil : auto.sorted()
        try writeJSON(l, layoutFile)
    }

    func layoutStamp() -> Double {
        ((try? FileManager.default.attributesOfItem(atPath: layoutFile.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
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

    /// Apply one edit; returns a short description for the commit message.
    static func apply(_ l: inout Layout, op: String, _ b: [String: Any], label: (String) -> String) throws -> String {
        let path = clean(b["path"] as? String ?? "")
        switch op {
        case "mkdir":
            guard !path.isEmpty, !under(path, LayoutMapper.unsorted) else { throw AppError("Choose a name (not inside Unsorted).") }
            l.folders.append(path)
            l.autoFolders?.removeAll { $0 == path }        // created on purpose: keep it
            return "new folder \(path)"
        case "rename", "move":
            guard l.folders.contains(path) else { throw AppError("Only your own folders can be renamed or moved.") }
            let parent = path.split(separator: "/").dropLast().joined(separator: "/")
            let name = path.split(separator: "/").last.map(String.init) ?? path
            let to: String
            if op == "rename" {
                let n = clean(b["name"] as? String ?? "")
                guard !n.isEmpty, !n.contains("/") else { throw AppError("Enter a name without slashes.") }
                to = parent.isEmpty ? n : parent + "/" + n
            } else {
                let dest = clean(b["to"] as? String ?? "")
                guard !under(dest, path) else { throw AppError("A folder cannot go inside itself.") }
                guard !under(dest, LayoutMapper.unsorted) else { throw AppError("Nothing can be placed inside Unsorted.") }
                to = dest.isEmpty ? name : dest + "/" + name
            }
            guard !l.folders.contains(to) || to == path else { throw AppError("\(to) already exists.") }
            l.folders = l.folders.map { under($0, path) ? rebase($0, from: path, to: to) : $0 }
            l.autoFolders = l.autoFolders?.map { under($0, path) ? rebase($0, from: path, to: to) : $0 }
            for i in l.placements.indices where under(l.placements[i].target, path) { l.placements[i].target = rebase(l.placements[i].target, from: path, to: to) }
            return "\(op) \(path) → \(to)"
        case "rmdir":
            guard l.folders.contains(path) else { throw AppError("Only your own folders can be deleted.") }
            let gone = l.placements.filter { under($0.target, path) }.count
            l.folders.removeAll { under($0, path) }
            l.autoFolders?.removeAll { under($0, path) }
            l.placements.removeAll { under($0.target, path) }
            return "delete folder \(path)" + (gone > 0 ? " (\(gone) placement\(gone == 1 ? "" : "s") back to Unsorted)" : "")
        case "place":
            let source = clean(b["source"] as? String ?? ""), target = clean(b["target"] as? String ?? "")
            let volume = (b["volume"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            guard !source.isEmpty || volume != nil else { throw AppError("Nothing to place.") }
            guard !under(target, LayoutMapper.unsorted) else { throw AppError("Nothing can be placed inside Unsorted.") }
            let merge = b["merge"] as? Bool ?? false
            l.placements.removeAll { $0.source == source && $0.volume == volume }
            // Same name for every drive: loose files placed in the same folder land together (and stay copies).
            let name: String? = source.isEmpty ? "Loose files" : nil
            l.placements.append(Placement(id: UUID().uuidString, source: source, volume: volume, target: target, merge: merge, name: name))
            if !target.isEmpty && !l.folders.contains(target) {
                l.folders.append(target)
                l.autoFolders = (l.autoFolders ?? []) + [target]
            }
            let what = source.isEmpty ? "loose files of \(label(volume!))" : source + (volume.map { " (\(label($0)))" } ?? "")
            return "place \(what) \(merge ? "into" : "in") \(target.isEmpty ? "top level" : target)"
        case "clear":
            // Remove every placement (and the folders that existed only for them); "all" also removes your folders.
            let n = l.placements.count, everything = (b["scope"] as? String) == "all"
            l.placements = []
            if everything { l.folders = []; l.autoFolders = nil }
            else { let auto = Set(l.autoFolders ?? []); l.folders.removeAll { auto.contains($0) }; l.autoFolders = nil }
            return everything ? "reset (all \(n) mappings and your folders removed)" : "all \(n) mappings removed"
        case "batch":
            let ops = b["ops"] as? [[String: Any]] ?? []
            guard !ops.isEmpty else { throw AppError("No changes to apply.") }
            var done: [String] = []
            for o in ops { done.append(try apply(&l, op: o["op"] as? String ?? "", o, label: label)) }
            return done.count == 1 ? done[0] : "\(done.count) changes: " + done.prefix(4).joined(separator: "; ") + (done.count > 4 ? "; …" : "")
        case "unplace":
            let id = b["id"] as? String ?? ""
            guard let p = l.placements.first(where: { $0.id == id }) else { throw AppError("Unknown placement.") }
            l.placements.removeAll { $0.id == id }
            // A folder that existed only for this placement goes too (if nothing else is in it).
            let t = p.target
            if l.autoFolders?.contains(t) == true, !l.placements.contains(where: { under($0.target, t) }),
               !l.folders.contains(where: { $0 != t && under($0, t) }) {
                l.folders.removeAll { $0 == t }; l.autoFolders?.removeAll { $0 == t }
            }
            return "\(p.source.isEmpty ? p.name ?? "loose files" : p.source) back to Unsorted"
        default:
            throw AppError("Unknown layout change \(op).")
        }
    }
}

struct LayoutMapper {
    static let unsorted = "Unsorted"
    let layout: Layout
    private var bySource: [String: [Placement]] = [:]

    init(_ layout: Layout) {
        self.layout = layout
        for p in layout.placements { bySource[p.source, default: []].append(p) }
    }

    var isEmpty: Bool { layout.placements.isEmpty }

    /// Where a placement's folder appears in the layout.
    static func root(_ p: Placement) -> String {
        if p.merge { return p.target }
        let name = p.name ?? p.source.split(separator: "/").last.map(String.init) ?? p.source
        return p.target.isEmpty ? name : p.target + "/" + name
    }

    /// Layout path of a file (physical path on `volume`).
    func map(_ path: String, volume: String) -> String {
        guard !isEmpty else { return path }
        let slash = path.lastIndex(of: "/")
        let parent = slash.map { String(path[..<$0]) } ?? ""
        let name = slash.map { String(path[path.index(after: $0)...]) } ?? path
        let vp = mapFolder(parent, volume: volume)
        return vp.isEmpty ? name : vp + "/" + name
    }

    /// Layout path of a physical folder ("" = the top of the volume). Files in it go to <result>/<name>.
    func mapFolder(_ folder: String, volume: String) -> String {
        guard !isEmpty else { return folder }
        if folder.isEmpty {
            // Loose files at the top of a volume: that volume's "" placement, if any.
            if let p = bySource[""]?.first(where: { $0.volume == volume }) { return LayoutMapper.root(p) }
            return LayoutMapper.unsorted
        }
        let comps = folder.split(separator: "/").map(String.init)
        // Longest folder prefix with a placement (a volume-specific one before an any-volume one).
        var k = comps.count
        while k >= 1 {
            let prefix = comps[0..<k].joined(separator: "/")
            if let ps = bySource[prefix], let p = ps.first(where: { $0.volume == volume }) ?? ps.first(where: { $0.volume == nil }) {
                let rest = comps[k...].joined(separator: "/")
                let r = LayoutMapper.root(p)
                return r.isEmpty ? rest : rest.isEmpty ? r : r + "/" + rest
            }
            k -= 1
        }
        return LayoutMapper.unsorted + "/" + folder
    }

    /// Every physical folder (with its volume restriction) that lands exactly on this layout folder.
    /// Several drive folders can feed one layout folder (e.g. PHOTOS and Photos both merged into PHOTOS).
    func sources(of folder: String, volumes: [String]) -> [(path: String, volume: String?)] {
        if folder.hasPrefix(LayoutMapper.unsorted + "/") { return [(String(folder.dropFirst(LayoutMapper.unsorted.count + 1)), nil)] }
        if isEmpty { return folder.isEmpty ? [] : [(folder, nil)] }
        var out: [(String, String?)] = []
        for p in layout.placements {
            let r = LayoutMapper.root(p)
            guard folder == r || r.isEmpty || folder.hasPrefix(r + "/") else { continue }
            let rest = folder == r ? "" : String(folder.dropFirst(r.isEmpty ? 0 : r.count + 1))
            let src = rest.isEmpty ? p.source : (p.source.isEmpty ? rest : p.source + "/" + rest)
            guard !src.isEmpty else { continue }
            // Keep it only if this placement really wins for that folder (a more specific one may take it elsewhere).
            let vols = p.volume.map { [$0] } ?? volumes
            if vols.contains(where: { mapFolder(src, volume: $0) == folder }) && !out.contains(where: { $0.0 == src && $0.1 == p.volume }) {
                out.append((src, p.volume))
            }
        }
        return out
    }

    /// For a layout folder: the physical folder it shows (to place it elsewhere), and the placement it is the root of.
    func source(of folder: String) -> (path: String, volume: String?, placement: Placement?)? {
        if folder.hasPrefix(LayoutMapper.unsorted + "/") { return (String(folder.dropFirst(LayoutMapper.unsorted.count + 1)), nil, nil) }
        if isEmpty { return folder.isEmpty ? nil : (folder, nil, nil) }
        var best: (path: String, volume: String?, placement: Placement?, len: Int)?
        for p in layout.placements {
            let r = LayoutMapper.root(p)
            guard folder == r || r.isEmpty || folder.hasPrefix(r + "/") else { continue }
            let rest = folder == r ? "" : String(folder.dropFirst(r.isEmpty ? 0 : r.count + 1))
            if best == nil || r.count > best!.len {
                best = (rest.isEmpty ? p.source : p.source + "/" + rest, p.volume, folder == r ? p : nil, r.count)
            }
        }
        return best.map { ($0.path, $0.volume, $0.placement) }
    }
}
