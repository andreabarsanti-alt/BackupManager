import Foundation

/// One writer at a time in a data folder, across threads and across accounts that have the app open on the same
/// (shared) folder: a lock in this process plus a file lock (flock) that macOS releases if the app dies.
/// Can be taken again by the thread that holds it.
final class DataLock: @unchecked Sendable {
    private let inner = NSRecursiveLock()
    private let path: String
    private var depth = 0
    private var fd: Int32 = -1

    private nonisolated(unsafe) static var all: [String: DataLock] = [:]
    private static let allLock = NSLock()
    /// The lock of a data folder (the same object for everyone in this process).
    /// `name`: another lock of the same folder (one sync at a time).
    static func of(_ root: URL, _ name: String = "backupmanager") -> DataLock {
        allLock.lock(); defer { allLock.unlock() }
        let key = root.standardizedFileURL.path
        if let l = all[key + "\t" + name] { return l }
        let l = DataLock(path: key, name); all[key + "\t" + name] = l; return l
    }

    private init(path: String, _ name: String) {
        // Inside .git, so that it is never part of the data.
        var isDir: ObjCBool = false
        let inGit = FileManager.default.fileExists(atPath: path + "/.git", isDirectory: &isDir) && isDir.boolValue
        self.path = path + (inGit ? "/.git/\(name).lock" : "/.\(name).lock")
    }

    func lock() {
        inner.lock()
        depth += 1
        guard depth == 1 else { return }
        fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o666)
        // Without a lock file (folder not writable) only this process is protected; writing fails there anyway.
        if fd >= 0 { while flock(fd, LOCK_EX) != 0 && errno == EINTR {} }
    }

    func unlock() {
        depth -= 1
        if depth == 0, fd >= 0 { flock(fd, LOCK_UN); close(fd); fd = -1 }
        inner.unlock()
    }
}

enum SharedFolder {
    /// A data folder in /Users/Shared is meant for every account of this Mac: its owner's app makes it writable for
    /// them (group staff, which every account is in). Files made later get the same from the app's umask.
    static func prepare(_ root: URL, under base: String = "/Users/Shared/") {
        let path = root.resolvingSymlinksInPath().path
        guard path.hasPrefix(base), let a = try? FileManager.default.attributesOfItem(atPath: path),
              (a[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { return }
        let mode = (a[.posixPermissions] as? NSNumber)?.intValue ?? 0
        if mode & 0o020 != 0 && (a[.groupOwnerAccountID] as? NSNumber)?.intValue == 20 { return }       // done before
        _ = try? Git(root: root).run("config", "core.sharedRepository", "group")
        // The folder itself last: it marks the job as done.
        for (tool, arg) in [("/usr/bin/chgrp", "staff"), ("/bin/chmod", "g+rwX")] {
            let inside = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).map { path + "/" + $0 }
            guard let r = try? runCommand(tool, ["-R", arg] + inside), r.status == 0 else { return }
        }
        _ = try? runCommand("/usr/bin/chgrp", ["staff", path]); _ = try? runCommand("/bin/chmod", ["g+rwx", path])
    }
}
