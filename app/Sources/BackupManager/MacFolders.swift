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
    var machine: String         // computer name when added
    var machineId: String       // hardware UUID of that Mac
    var user: String            // account that added it
    var added: String
}

enum Machine {
    /// Hardware UUID of this Mac (IOPlatformUUID).
    static let id: String = {
        let e = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(e) }
        return (IORegistryEntryCreateCFProperty(e, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String) ?? "unknown"
    }()
    static var name: String { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }
    static var user: String { NSUserName() }
    /// The "drive" a Mac folder lives on, for counting copies: one per Mac.
    static func diskKey(_ machineId: String) -> String { "MAC-" + machineId }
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
        if let existing = all.values.first(where: { $0.machineId == Machine.id && $0.path == p }) {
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

    /// Whether this Mac and account can scan the folder.
    func isHere(_ f: FolderRecord) -> Bool { f.machineId == Machine.id && FileManager.default.isReadableFile(atPath: f.path) }
}

// MARK: - Backup status of a Mac folder

struct FolderStatus: Codable {
    var files = Tally()
    var notBacked = Tally()                 // no copy on any drive
    var backed = Tally()                    // at least one copy on a drive
    var drives: [String: Int] = [:]         // drive label → files with a copy there
    var subfolders: [String: [Int64]] = [:] // top-level subfolder → [files, bytes, not-backed files, not-backed bytes]
    var examples: [DiffFile] = []           // not backed up (≤ 1000)
}

/// Which drives hold a file with each copy key (same file name, folder name, size, date). Drive volumes only.
func driveIndex(_ lists: [(diskKey: String, files: [FileEntry])]) -> [String: Set<String>] {
    var idx: [String: Set<String>] = [:]
    for (disk, files) in lists {
        for f in files { idx[SuperTree.copyKey(f.path, f.size, f.mtime), default: []].insert(disk) }
    }
    return idx
}

func folderStatus(_ folder: FolderRecord, _ files: [FileEntry], index: [String: Set<String>], label: (String) -> String) -> FolderStatus {
    var s = FolderStatus()
    var subs: [String: [Int64]] = [:]
    for f in files {
        // The folder's own name counts as the parent of its top-level files, as on a drive (e.g. PHOTOS/Trip/x.jpg).
        let disks = index[SuperTree.copyKey(folder.name + "/" + f.path, f.size, f.mtime)] ?? []
        s.files.add(f.size)
        let top = f.path.contains("/") ? String(f.path.split(separator: "/")[0]) : ""
        var t = subs[top] ?? [0, 0, 0, 0]
        t[0] += 1; t[1] += f.size
        if disks.isEmpty {
            s.notBacked.add(f.size); t[2] += 1; t[3] += f.size
            if s.examples.count < 1000 { s.examples.append(DiffFile(path: f.path, size: f.size, mtime: f.mtime)) }
        } else {
            s.backed.add(f.size)
            for d in disks { s.drives[label(d), default: 0] += 1 }
        }
        subs[top] = t
    }
    s.subfolders = subs
    return s
}
