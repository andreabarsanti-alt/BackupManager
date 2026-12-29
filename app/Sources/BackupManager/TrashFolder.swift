import Foundation

/// Moving things to a drive's Trash. The Finder does not see a Trash folder (`.Trashes/<account>`) made after the drive was
/// connected, as happens the first time an account trashes something there: its Trash looks empty, and emptying it frees
/// nothing, until the drive is connected again. (Tried without effect: NSWorkspace.recycle, noteFileSystemChanged, the
/// Finder's `update`. A delete by the Finder helps, but controlling it needs a permission.) So the user is told.
enum TrashFolder {
    private static let lock = NSLock()
    private static var new = Set<String>()        // mounts whose Trash folder was made during this connection

    static func move(_ path: String, on mount: String, directory: Bool = true) throws {
        let mine = mount + "/.Trashes/\(getuid())", there = access(mine, F_OK) == 0
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path, isDirectory: directory), resultingItemURL: nil)
        if !there, access(mine, F_OK) == 0 { lock.lock(); new.insert(mount); lock.unlock() }
    }

    /// Whether the Finder will show what was moved only after the drive is connected again.
    static func hidden(_ mount: String) -> Bool { lock.lock(); defer { lock.unlock() }; return new.contains(mount) }
    static func unmounted(_ mount: String) { lock.lock(); new.remove(mount); lock.unlock() }
}
