import AppKit
import Foundation

/// The files Final Cut and iMovie make from the originals, in the libraries of a connected volume, and moving some of them
/// to the Trash when the user asks. They can take hundreds of GB.
///   - Render files and analysis files are offered, but only when the event has originals on the drive and none is a link to
///     a file that is not there (media left in place, on a Mac or another drive), and every proxy or optimized file has an
///     original of its name: they are made again from those.
///   - Transcoded media (proxies, optimized media) is NEVER removed, whatever is found: when an original is lost, its proxy
///     is the only copy of the video, and an original of the same name (IMG_0001) can be another video. `clean` has no way
///     to reach it: it takes only what is in `removable`.
/// What stays is shown with the reason. Looked at on the drive now, and again just before anything is moved.
enum Caches {
    struct Item: Codable {
        var path: String              // the cache folder, relative to the volume: <library>/<event>/Render Files
        var library: String; var event: String; var kind: String
        var files: Int; var bytes: Int64
        var keep: String?             // why it is not offered
    }
    static let kinds = ["Render Files", "Transcoded Media", "Analysis Files"]
    static let removable: Set<String> = ["Render Files", "Analysis Files"]
    static let libraryTypes: Set<String> = ["fcpbundle", "imovielibrary"]

    /// `libraries`: paths of libraries on the volume.
    static func find(_ mount: String, _ libraries: [String]) -> [Item] {
        var out: [Item] = []
        for lib in libraries where libraryTypes.contains((lib as NSString).pathExtension.lowercased()) {
            let root = mount + "/" + lib
            for event in names(root) ?? [] where !event.hasPrefix(".") && kindOf(root + "/" + event) == S_IFDIR {
                let dir = root + "/" + event
                var caches: [(kind: String, c: Content)] = []
                for k in kinds where kindOf(dir + "/" + k) == S_IFDIR {
                    let c = content(dir + "/" + k)
                    if c.bytes > 0 { caches.append((k, c)) }
                }
                if caches.isEmpty { continue }
                let o = content(dir + "/Original Media")
                // Proxies and optimized media with no original: the event cannot make its files again, so nothing of it goes. An
                // "original" that is the proxy itself (a link or hard link to it) is none.
                let made = content(dir + "/Transcoded Media"), own = Set(made.ids)
                let originals = Set(zip(o.files, o.ids).filter { !own.contains($0.1) }.map { stem($0.0) })
                let alone = made.files.filter { !originals.contains(stem($0)) }.count
                for (k, c) in caches {
                    var keep: String?
                    if !removable.contains(k) {
                        let n = alone
                        keep = "proxies and optimized media are never removed" + (n > 0 ? ": \(n) of these \(c.files.count) ha\(n == 1 ? "s" : "ve") no original in the event and may be the only copy" : "")
                    }
                    else if o.missing > 0 { keep = "\(o.missing) original\(o.missing == 1 ? " is" : "s are") not on this drive or cannot be reached" }
                    else if o.files.isEmpty { keep = "the event has no originals" }
                    else if alone > 0 { keep = "\(alone) proxies or optimized files have no original in the event" }
                    else if !o.whole || !c.whole || !made.whole || c.links > 0 { keep = "could not be read completely" }
                    out.append(Item(path: "\(lib)/\(event)/\(k)", library: (lib as NSString).lastPathComponent, event: event, kind: k, files: c.files.count, bytes: c.bytes, keep: keep))
                }
            }
        }
        return out.sorted { ($0.bytes, $1.path) > ($1.bytes, $0.path) }
    }

    struct Cleaned: Encodable { var moved = 0; var bytes: Int64 = 0; var kept = 0; var failed: [String] = []; var hidden = false }

    /// Move what is in these cache folders to the volume's Trash (the folders stay, empty, as Final Cut leaves them). Each
    /// must still be offered now.
    static func clean(_ mount: String, _ libraries: [String], _ paths: [String]) -> Cleaned {
        let offered = Dictionary(find(mount, libraries).filter { $0.keep == nil }.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var r = Cleaned()
        for p in paths {
            guard let item = offered[p], removable.contains((p as NSString).lastPathComponent) else { r.kept += 1; continue }
            var ok = true
            for n in names(mount + "/" + p) ?? [] where n != ".DS_Store" {
                do { try TrashFolder.move(mount + "/" + p + "/" + n, on: mount) }
                catch { ok = false; r.failed.append("\(p)/\(n): \(error.localizedDescription)") }
            }
            if ok { r.moved += 1; r.bytes += item.bytes }
        }
        r.hidden = TrashFolder.hidden(mount)
        return r
    }

    private static func stem(_ name: String) -> String { (name as NSString).deletingPathExtension.precomposedStringWithCanonicalMapping.lowercased() }
    private static func kindOf(_ path: String) -> mode_t? { var s = stat(); return lstat(path, &s) == 0 ? s.st_mode & S_IFMT : nil }
    private static func names(_ path: String) -> [String]? { try? FileManager.default.contentsOfDirectory(atPath: path) }

    /// The files in a folder at any depth, by name (links that lead to a file count as files). `missing`: links that lead
    /// nowhere, or to an empty file. `whole`: everything in it could be read.
    private struct Content { var files: [String] = []; var ids: [String] = []; var bytes: Int64 = 0; var links = 0; var missing = 0; var whole = true }
    private static func content(_ path: String) -> Content {
        var r = Content()
        func walk(_ dir: String) {
            guard let all = names(dir) else { r.whole = false; return }
            for n in all where !n.hasPrefix(".") {
                let p = dir + "/" + n
                var s = stat()
                guard lstat(p, &s) == 0 else { r.whole = false; continue }
                switch s.st_mode & S_IFMT {
                case S_IFDIR: walk(p)
                case S_IFLNK:
                    r.links += 1
                    if stat(p, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_size > 0 { r.files.append(n); r.ids.append("\(s.st_dev):\(s.st_ino)") } else { r.missing += 1 }
                default: r.files.append(n); r.ids.append("\(s.st_dev):\(s.st_ino)"); r.bytes += Int64(s.st_size)
                }
            }
        }
        if kindOf(path) == S_IFDIR { walk(path) }
        return r
    }
}

extension API {
    /// The volume's libraries, as measured after its last complete scan.
    private func libraryPaths(_ uuid: String) -> [String] {
        db.libraries(uuid, scan: db.scans(uuid).last { $0.status == "complete" })?.libraries.map(\.name) ?? []
    }

    func appCaches(_ uuid: String) -> [Caches.Item] {
        guard let m = Hardware.connected().flatMap(\.volumes).first(where: { $0.uuid == uuid })?.mount, access(m, W_OK) == 0 else { return [] }
        return Caches.find(m, libraryPaths(uuid))
    }

    func cleanCaches(_ uuid: String, _ paths: [String]) throws -> Caches.Cleaned {
        guard db.volumes()[uuid] != nil else { throw AppError("Unknown volume.") }
        guard !scanningVolumes().contains(uuid) else { throw AppError("Wait for the scan to finish first.") }
        let apps = DispatchQueue.main.sync { NSWorkspace.shared.runningApplications.filter { ["com.apple.FinalCut", "com.apple.FinalCutTrial", "com.apple.iMovieApp"].contains($0.bundleIdentifier ?? "") }.compactMap(\.localizedName) }
        guard apps.isEmpty else { throw AppError("Quit \(apps.joined(separator: " and ")) first.") }
        return Caches.clean(try currentRoot(uuid), libraryPaths(uuid), paths)
    }
}
