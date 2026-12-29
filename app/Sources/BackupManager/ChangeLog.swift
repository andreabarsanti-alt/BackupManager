import CoreServices
import Foundation

/// Whether a connected drive was changed after its last scan, without scanning it again. macOS keeps on every volume a log
/// of the files changed (`.fseventsd`), which travels with the drive: other Macs write to it too. A scan saves its place in
/// that log (LogPoint) before it starts; later the app asks what came after, then lists only the folders named and
/// compares them with the scan's file list. "Unchanged" is said only when the log surely reaches back to the scan:
///   - the log has the same ID (macOS makes a new one when it discards the log), and
///   - it still has an entry as old as the scan's place (old entries are dropped first; every connection adds one), and
///   - the space used is about what it was (systems that do not write the log: Windows, Linux).
/// Otherwise the answer is "unknown". What happens inside libraries, apart from the originals, is not looked at.

struct LogPoint: Codable, Equatable {
    var log: String?              // the log's ID; nil: worked out from the date of a scan that saved no place
    var event: String             // the last entry then (a UInt64, too large for JSON numbers in JavaScript)
}

struct ChangeCheck: Codable {
    var state: String             // unchanged | changed | unknown
    var checkedAt: String
    var scannedAt: String         // the scan it is about
    var reason: String?           // unknown: why
    var added = 0, removed = 0, modified = 0
    var folders: [String] = []    // where (at most 50)
    var folderCount = 0
}

enum ChangeLog {
    struct Event { var id: UInt64; var flags: UInt32; var path: String }
    private final class Box { var events: [Event] = []; let done = DispatchSemaphore(value: 0) }

    private static func device(_ mount: String) -> dev_t? { var s = stat(); return lstat(mount, &s) == 0 ? s.st_dev : nil }

    /// The volume's whole log, oldest entries included. Nil: no log, or it was not read in time.
    static func read(_ mount: String) -> (log: String, events: [Event])? {
        guard let dev = device(mount), let id = FSEventsCopyUUIDForDevice(dev) else { return nil }
        let box = Box()
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(box).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, n, paths, flags, ids in
            let box = Unmanaged<Box>.fromOpaque(info!).takeUnretainedValue()
            let p = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            for i in 0..<n where i < p.count {
                if flags[i] & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 { box.done.signal(); return }
                box.events.append(Event(id: ids[i], flags: flags[i], path: p[i]))
            }
        }
        guard let s = FSEventStreamCreateRelativeToDevice(nil, callback, &ctx, dev, [""] as CFArray, 0, 0,
                                                          UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)) else { return nil }
        let queue = DispatchQueue(label: "changelog")
        FSEventStreamSetDispatchQueue(s, queue)
        let ok = FSEventStreamStart(s) && box.done.wait(timeout: .now() + 60) == .success
        FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s)
        queue.sync {}                                   // no callback is running any more
        return ok ? (CFUUIDCreateString(nil, id) as String, box.events) : nil
    }

    /// The place in the log now: its last entry.
    static func point(_ mount: String) -> LogPoint? {
        guard let l = read(mount), let e = l.events.map(\.id).max() else { return nil }
        return LogPoint(log: l.log, event: String(e))
    }

    /// The place in the log at a past time, for scans that did not save it. Nil when the log does not go back that far.
    static func point(_ mount: String, before: Date) -> LogPoint? {
        guard let dev = device(mount) else { return nil }
        let e = FSEventsGetLastEventIdForDeviceBeforeTime(dev, before.timeIntervalSince1970)
        return e == 0 ? nil : LogPoint(log: nil, event: String(e))
    }

    /// Compare a volume with its scan. `tree`: the scan's file list, asked for only when something was touched.
    static func check(_ mount: String, scannedAt: String, since point: LogPoint?, used: Int64?, tree: () throws -> FolderTree) -> ChangeCheck {
        var r = ChangeCheck(state: "unknown", checkedAt: isoNow(), scannedAt: scannedAt)
        func unknown(_ why: String) -> ChangeCheck { r.state = "unknown"; r.reason = why; return r }
        guard let point, let start = UInt64(point.event) else { return unknown("the drive's change log does not go back to this scan") }
        guard let l = read(mount) else { return unknown("macOS has no change log for this drive, or did not answer") }
        guard point.log == nil || point.log == l.log else { return unknown("the drive's change log was reset after the scan") }
        guard l.events.contains(where: { $0.id <= start }) else { return unknown("the drive's change log no longer goes back to the scan") }

        // The folders to look at: alone, or with everything inside (a folder created, moved or renamed).
        var alone = Set<String>(), whole = Set<String>()
        for e in l.events where e.id > start {
            let f = Int(e.flags)
            if f & kFSEventStreamEventFlagEventIdsWrapped != 0 { return unknown("the drive's change log started again after the scan") }
            if f & (kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount) != 0 { continue }
            let parts = e.path.precomposedStringWithCanonicalMapping.split(separator: "/").map(String.init)
            let path = parts.joined(separator: "/"), parent = parts.dropLast().joined(separator: "/")
            if f & kFSEventStreamEventFlagMustScanSubDirs != 0 { if Scanner.walks(parts) { whole.insert(path) }; continue }
            let isDir = f & kFSEventStreamEventFlagItemIsDir != 0
            let isItem = f & (kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemIsSymlink) != 0
            if isDir || !isItem {
                guard Scanner.walks(parts) else { continue }
                if !isItem && !isDir { alone.insert(path) }
                else if f & (kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed) != 0 { whole.insert(path) }
            }
            if isItem, !parts.isEmpty, Scanner.lists(parts) { alone.insert(parent) }
        }
        if !alone.isEmpty || !whole.isEmpty {
            if alone.count + whole.count > 20_000 { return unknown("very many folders were touched after the scan") }
            guard let t = try? tree() else { return unknown("the scan's file list could not be read") }
            var before: [String: FileEntry] = [:], now: [String: FileEntry] = [:], unreadable: [String] = []
            func listed(_ dir: String, _ deep: Bool) {
                guard let f = t.folders[dir] else { return }
                for i in f.direct { before[t.files[i].path] = t.files[i] }
                if deep { for s in f.subfolders { listed(dir.isEmpty ? s : dir + "/" + s, true) } }
            }
            for d in whole { listed(d, true); found(mount, d, true, &now, &unreadable) }
            for d in alone { listed(d, false); found(mount, d, false, &now, &unreadable) }
            // Unplugged meanwhile, or a folder that cannot be opened: missing files say nothing.
            guard diskPresent(mount: mount) else { return unknown("the drive was disconnected during the check") }
            if let u = unreadable.first(where: { u in before.keys.contains { u.isEmpty || $0.hasPrefix(u + "/") } }) { return unknown("the folder \(u) could not be opened") }
            var places = Set<String>()
            func at(_ p: String) { places.insert(p.lastIndex(of: "/").map { String(p[..<$0]) } ?? "") }
            for (p, f) in now {
                if let b = before[p] { if b.size != f.size || b.mtime != f.mtime { r.modified += 1; at(p) } } else { r.added += 1; at(p) }
            }
            for p in before.keys where now[p] == nil { r.removed += 1; at(p) }
            if !places.isEmpty {
                r.state = "changed"; r.folderCount = places.count; r.folders = Array(places.sorted().prefix(50))
                return r
            }
        }
        if let used, let n = Space.used(mount), abs(n - used) > 1_000_000_000 {
            return unknown("the log shows no change to the files, but the space used is \(n > used ? "more" : "less") than at the scan by \(ByteCountFormatter.string(fromByteCount: abs(n - used), countStyle: .file)) (emptying the Trash does this too)")
        }
        r.state = "unchanged"
        return r
    }

    /// The files a scan would list in a folder now (with those in its subfolders if `deep`).
    private static func found(_ mount: String, _ dir: String, _ deep: Bool, _ out: inout [String: FileEntry], _ unreadable: inout [String]) {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let full = dir.isEmpty ? mount : mount + "/" + dir
        var s = stat()
        guard lstat(full, &s) == 0, s.st_mode & S_IFMT == S_IFDIR else { return }        // no longer a folder
        guard let items = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: full, isDirectory: true), includingPropertiesForKeys: Array(keys)) else {
            unreadable.append(dir); return
        }
        for url in items {
            let rel = (dir.isEmpty ? "" : dir + "/") + url.lastPathComponent.precomposedStringWithCanonicalMapping
            guard let v = try? url.resourceValues(forKeys: keys), v.isSymbolicLink != true else { continue }
            let parts = rel.split(separator: "/").map(String.init)
            if v.isDirectory == true {
                if deep && Scanner.walks(parts) { autoreleasepool { found(mount, rel, true, &out, &unreadable) } }
            } else if Scanner.lists(parts) {
                out[rel] = FileEntry(path: rel, size: Int64(v.fileSize ?? 0), mtime: Int64(v.contentModificationDate?.timeIntervalSince1970 ?? 0))
            }
        }
    }
}

extension Scanner {
    private static func library(_ parts: [String]) -> Int? {
        parts.firstIndex { p in p.lastIndex(of: ".").map { libraryExtensions.contains(p[p.index(after: $0)...].lowercased()) } ?? false }
    }
    /// Whether a scan goes into this folder (path from the volume's top): the same rules as `scan`.
    static func walks(_ dir: [String]) -> Bool {
        guard let first = dir.first else { return true }
        if systemNames.contains(first) { return false }
        guard let li = library(dir) else { return true }
        if dir[li].lowercased().hasSuffix(".lrdata") { return false }
        for (n, name) in dir[(li + 1)...].map({ $0.lowercased() }).enumerated() {
            if originalFolders.contains(name) { return true }
            if regenerable.contains(name) || name.hasPrefix(".") || n >= 2 { return false }
        }
        return true
    }
    /// Whether a scan lists this file: the same rules as `scan`.
    static func lists(_ file: [String]) -> Bool {
        guard let name = file.last, walks(file.dropLast()) else { return false }
        if file.count == 1 && systemNames.contains(name) || name == ".DS_Store" || name.hasPrefix("._") || isSyncFile(name) { return false }
        guard let li = library(file) else { return true }
        return file[(li + 1)...].dropLast().contains { originalFolders.contains($0.lowercased()) }
    }
}

// MARK: - For the page

extension API {
    private var changesFile: URL { jobsDir.deletingLastPathComponent().appendingPathComponent("changes.json") }

    /// Volume → changed since its last complete scan or not. Connected volumes are looked at now (an answer less than a
    /// minute old is used again unless `fresh`); the others show their last answer on this Mac, if it is about the same scan.
    func changeChecks(fresh: Bool = false) -> [String: ChangeCheck] {
        changesLock.lock(); defer { changesLock.unlock() }
        if changes == nil { changes = (try? Data(contentsOf: changesFile)).flatMap { try? JSON.decoder.decode([String: ChangeCheck].self, from: $0) } ?? [:] }
        let vols = db.activeVolumes()
        var scans: [String: ScanRecord] = [:]
        for u in vols.keys where db.fileListStamp(u) != nil { scans[u] = db.scans(u).last { $0.status == "complete" } }
        let scanning = scanningVolumes()
        let todo = Hardware.connected(fresh: fresh).flatMap(\.volumes).filter { v in
            guard let s = scans[v.uuid], !scanning.contains(v.uuid) else { return false }
            guard !fresh, let c = changesAt[v.uuid], changes![v.uuid]?.scannedAt == s.scannedAt, c.list == db.fileListStamp(v.uuid) else { return true }
            return Date().timeIntervalSince(c.at) > 60
        }
        var done: [String: ChangeCheck] = [:]
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: todo.count) { i in
            let v = todo[i], s = scans[v.uuid]!
            // An older scan saved no place: take the log's last entry before the scan began.
            let point = s.logPoint ?? ISO8601DateFormatter().date(from: s.scannedAt).flatMap { ChangeLog.point(v.mount, before: $0.addingTimeInterval(-s.durationS - 60)) }
            let c = ChangeLog.check(v.mount, scannedAt: s.scannedAt, since: point, used: s.usedBytes) { try self.tree(v.uuid) }
            lock.lock(); done[v.uuid] = c; lock.unlock()
        }
        for (u, c) in done { changes![u] = c; changesAt[u] = (Date(), db.fileListStamp(u)) }
        if !done.isEmpty, let d = try? JSON.encoder(pretty: false).encode(changes!) { try? d.write(to: changesFile, options: .atomic) }
        return changes!.filter { u, c in scans[u]?.scannedAt == c.scannedAt && !scanning.contains(u) }
    }
}
