import Foundation
import IOKit

/// Folders on a Mac that should be backed up (data/folders.json). Kept in git, so every account
/// and every Mac sharing the data sees them; a folder can be scanned only on its own Mac and account.
/// Its content is stored like a volume's: data/files/<id>.tsv and data/scans/<id>.jsonl.
/// Removing a folder from the list never touches the folder itself.

struct FolderRecord: Codable {
    var id: String              // "MAC-<UUID>"
    var name: String            // the folder's name (last path component)
    var path: String            // absolute path on its Mac
    var machine: String         // the Mac's chosen name (see Machine); identifies the Mac
    var machineId: String       // hardware UUID of that Mac (reference only)
    var user: String            // account that added it
    var added: String
}

/// This Mac's name: chosen by the user, shared by every app and account on the Mac, never synced
/// (/Users/Shared/.machine-name, one line). A Mac folder is "on this Mac" when its `machine` equals it, so a
/// replacement Mac that takes the old name takes over its folders. Until a name is chosen, the computer name.
enum Machine {
    static let nameFile = URL(fileURLWithPath: "/Users/Shared/.machine-name")

    /// Hardware UUID of this Mac (IOPlatformUUID); recorded for reference and to adopt old records.
    static let id: String = {
        let e = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(e) }
        return (IORegistryEntryCreateCFProperty(e, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String) ?? "unknown"
    }()
    static var computerName: String { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }
    /// The name chosen for this Mac, if any.
    static var chosenName: String? {
        let s = (try? String(contentsOf: nameFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return s.isEmpty ? nil : s
    }
    static var name: String { chosenName ?? computerName }
    static func setName(_ n: String) throws {
        let s = n.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { throw AppError("The name can't be empty.") }
        try (s + "\n").write(to: nameFile, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o664], ofItemAtPath: nameFile.path)   // other accounts may rename
    }
    static var user: String { NSUserName() }
    /// The "drive" a Mac folder lives on, for counting copies: one per Mac.
    static func diskKey(_ machine: String) -> String { "MAC-" + machine }
}

extension Database {
    private var foldersFile: URL { dir.appendingPathComponent("folders.json") }

    func folders() -> [String: FolderRecord] {
        (try? Data(contentsOf: foldersFile)).flatMap { try? JSON.decoder.decode([String: FolderRecord].self, from: $0) } ?? [:]
    }

    @discardableResult
    func addFolder(path: String) throws -> FolderRecord {
        lock.lock(); defer { lock.unlock() }
        var all = folders()
        let p = URL(fileURLWithPath: path).standardizedFileURL.path
        if let existing = all.values.first(where: { $0.machine == Machine.name && $0.path == p }) {
            throw AppError("\(existing.name) is already in the list.")
        }
        let f = FolderRecord(id: "MAC-" + UUID().uuidString, name: (p as NSString).lastPathComponent, path: p,
                             machine: Machine.name, machineId: Machine.id, user: Machine.user, added: isoNow())
        all[f.id] = f
        try writeJSON(all, foldersFile)
        return f
    }

    func removeFolder(_ id: String) throws {
        lock.lock(); defer { lock.unlock() }
        var all = folders()
        guard all.removeValue(forKey: id) != nil else { throw AppError("Unknown folder.") }
        try writeJSON(all, foldersFile)
        forgetContent(id)
    }

    /// Whether the folder is on this Mac (by the Mac's name).
    func onThisMac(_ f: FolderRecord) -> Bool { f.machine == Machine.name }

    /// Whether this Mac and account can scan the folder.
    func isHere(_ f: FolderRecord) -> Bool { onThisMac(f) && FileManager.default.isReadableFile(atPath: f.path) }

    /// Folders added on this hardware before it had its current name take that name (one-time, and after a
    /// rename). Returns the folders' names when any changed; the caller commits.
    func adoptFolders(renamingFrom old: String? = nil) throws -> [String] {
        lock.lock(); defer { lock.unlock() }
        var all = folders(), changed: [String] = []
        for (k, f) in all where f.machine != Machine.name && (f.machineId == Machine.id || (old != nil && f.machine == old)) {
            all[k]?.machine = Machine.name; all[k]?.machineId = Machine.id; changed.append(f.name)
        }
        if !changed.isEmpty { try writeJSON(all, foldersFile) }
        return changed
    }

    /// Machines other than this one that folders are listed for, with their hardware ids.
    func otherMachines() -> [String: Set<String>] {
        var m: [String: Set<String>] = [:]
        for f in folders().values where f.machine != Machine.name { m[f.machine, default: []].insert(f.machineId) }
        return m
    }
}

// MARK: - Backup status of a Mac folder

struct FolderStatus: Codable {
    var files = Tally()
    var notBacked = Tally()                 // no copy on any drive, in any folder
    var backed = Tally()                    // a copy on a drive in a folder with the same name
    var elsewhere = Tally()                 // no such copy, but the same file (name, size, date) in another folder on a drive
    var drives: [String: Int] = [:]         // drive label → files with a copy there (same folder name)
    var elsewhereDrives: [String: Int] = [:] // drive label → files found there only in another folder
    var subfolders: [String: [Int64]] = [:] // top-level subfolder → [files, bytes, not-backed files, not-backed bytes, elsewhere files, elsewhere bytes]
    var examples: [DiffFile] = []           // not backed up (≤ 1000)
    var elsewhereExamples: [DiffFile] = []  // in another folder (≤ 1000); otherPath = "<drive label>: <path on the drive>"
}

/// Copy keys of the scanned drives. `byFolder`: same file name, folder name, size, date (a copy, as everywhere in the
/// app). `byFile`: same file name, size and date in any folder, with one place it is (a renamed file never matches).
struct DriveIndex {
    var byFolder: [String: Set<String>] = [:]
    var byFile: [String: (disks: Set<String>, disk: String, path: String)] = [:]

    static func fileKey(_ path: String, _ size: Int64, _ mtime: Int64) -> String {
        let name = path.lastIndex(of: "/").map { path[path.index(after: $0)...] } ?? Substring(path)
        return "\(name)\t\(size)\t\(mtime)"
    }
}

/// Which drives hold each file. Drive volumes only. `byFile` keeps only the keys in `wanted` (the Mac folders'
/// files), so it stays small however many files the drives hold.
func driveIndex(_ lists: [(diskKey: String, files: [FileEntry])], wanted: Set<String>) -> DriveIndex {
    var idx = DriveIndex()
    for (disk, files) in lists {
        for f in files {
            idx.byFolder[SuperTree.copyKey(f.path, f.size, f.mtime), default: []].insert(disk)
            let k = DriveIndex.fileKey(f.path, f.size, f.mtime)
            guard wanted.contains(k) else { continue }
            if idx.byFile[k] != nil { idx.byFile[k]!.disks.insert(disk) } else { idx.byFile[k] = ([disk], disk, f.path) }
        }
    }
    return idx
}

/// The folder's files with no copy on a drive (`none`) and those a drive has only in another folder (`elsewhere`).
func folderGaps(_ folder: FolderRecord, _ files: [FileEntry], index: DriveIndex) -> (none: [FileEntry], elsewhere: [FileEntry]) {
    var none: [FileEntry] = [], elsewhere: [FileEntry] = []
    for f in files where index.byFolder[SuperTree.copyKey(folder.name + "/" + f.path, f.size, f.mtime)] == nil {
        if index.byFile[DriveIndex.fileKey(f.path, f.size, f.mtime)] != nil { elsewhere.append(f) } else { none.append(f) }
    }
    return (none, elsewhere)
}

func folderStatus(_ folder: FolderRecord, _ files: [FileEntry], index: DriveIndex, label: (String) -> String) -> FolderStatus {
    var s = FolderStatus()
    var subs: [String: [Int64]] = [:]
    for f in files {
        // The folder's own name counts as the parent of its top-level files, as on a drive (e.g. PHOTOS/Trip/x.jpg).
        let disks = index.byFolder[SuperTree.copyKey(folder.name + "/" + f.path, f.size, f.mtime)] ?? []
        s.files.add(f.size)
        let top = f.path.contains("/") ? String(f.path.split(separator: "/")[0]) : ""
        var t = subs[top] ?? [0, 0, 0, 0, 0, 0]
        t[0] += 1; t[1] += f.size
        if !disks.isEmpty {
            s.backed.add(f.size)
            for d in disks { s.drives[label(d), default: 0] += 1 }
        } else if let e = index.byFile[DriveIndex.fileKey(f.path, f.size, f.mtime)] {
            s.elsewhere.add(f.size); t[4] += 1; t[5] += f.size
            for d in e.disks { s.elsewhereDrives[label(d), default: 0] += 1 }
            if s.elsewhereExamples.count < 1000 {
                s.elsewhereExamples.append(DiffFile(path: f.path, size: f.size, mtime: f.mtime, otherPath: "\(label(e.disk)): \(e.path)"))
            }
        } else {
            s.notBacked.add(f.size); t[2] += 1; t[3] += f.size
            if s.examples.count < 1000 { s.examples.append(DiffFile(path: f.path, size: f.size, mtime: f.mtime)) }
        }
        subs[top] = t
    }
    s.subfolders = subs
    return s
}
