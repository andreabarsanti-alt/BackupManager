import Foundation

/// Moving things to a drive's Trash. The Finder does not see a Trash folder (`.Trashes/<account>`) made after the drive was
/// connected, as happens the first time an account trashes something there: its Trash looks empty, and emptying it frees
/// nothing, until the drive is connected again. (Tried without effect: NSWorkspace.recycle, noteFileSystemChanged, the
/// Finder's `update`. A delete by the Finder helps, but controlling it needs a permission.) So the app
/// offers to reconnect it: unmounting and mounting the volume again is enough.
enum TrashFolder {
    private static let lock = NSLock()
    private static var new = Set<String>()        // mounts whose Trash folder was made during this connection
    private static var expected = Set<String>()   // mounts without one, for which a job that deletes was written

    static func move(_ path: String, on mount: String, directory: Bool = true) throws {
        let mine = mount + "/.Trashes/\(getuid())", there = access(mine, F_OK) == 0
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path, isDirectory: directory), resultingItemURL: nil)
        if !there, access(mine, F_OK) == 0 { lock.lock(); new.insert(mount); lock.unlock() }
    }

    /// A FreeFileSync job is about to send files to this drive's Trash: if this account has none there yet, FreeFileSync will make it.
    static func expect(_ mount: String) {
        guard mount.hasPrefix("/Volumes/"), access(mount + "/.Trashes/\(getuid())", F_OK) != 0 else { return }
        lock.lock(); expected.insert(mount); lock.unlock()
    }

    /// Whether the Finder will show what was moved only after the drive is connected again.
    static func hidden(_ mount: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if expected.contains(mount), access(mount + "/.Trashes/\(getuid())", F_OK) == 0 { expected.remove(mount); new.insert(mount) }
        return new.contains(mount)
    }
    /// Whether FreeFileSync is running, in any account. Between two files it holds nothing open, so macOS would let a drive go in
    /// the middle of a job.
    static func jobRunning() -> Bool { ((try? runCommand("/usr/bin/pgrep", ["^FreeFileSync"], timeout: 5))?.status ?? 0) != 1 }

    /// Unmount the volume and mount it again. Never forced: macOS refuses while something uses it.
    static func reconnect(_ mount: String, uuid: String, name: String) throws {
        guard mount.hasPrefix("/Volumes/"), let dev = mountTable()?.first(where: { $0.mount == mount })?.device, dev.hasPrefix("/dev/disk"),
              diskutilInfo(dev)?["VolumeUUID"] as? String == uuid else { throw AppError("Connect \(name) first.") }
        func mounted() -> Bool { mountTable()?.contains { $0.device == dev } ?? true }
        let out = try? runCommand("/usr/sbin/diskutil", ["unmount", dev], timeout: 60)
        if out?.status != 0, mounted() {
            throw AppError("macOS did not let go of \(name): something is using it. Close the windows and apps that use it and try again, or eject it and connect it again. Nothing was changed.")
        }
        for _ in 0..<3 {
            if (try? runCommand("/usr/sbin/diskutil", ["mount", dev], timeout: 60))?.status == 0 || mounted() { unmounted(mount); return }
            Thread.sleep(forTimeInterval: 1)
        }
        throw AppError("\(name) was disconnected but did not come back. Unplug it and connect it again; its files are not affected.")
    }

    static func unmounted(_ mount: String) { lock.lock(); new.remove(mount); expected.remove(mount); lock.unlock() }
}
