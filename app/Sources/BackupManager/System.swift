import Foundation

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct TimedOut: Error {}

/// Run a command with a time limit. On timeout the command is killed and `TimedOut` is thrown; the app does
/// not wait for it (a command stuck on a vanished drive may not die at once).
func runCommand(_ executable: String, _ args: [String], timeout: Double, stderr: Bool = true) throws -> (status: Int32, output: String, data: Data) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = args
    var env = ProcessInfo.processInfo.environment
    env["LC_ALL"] = "C"
    p.environment = env
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = stderr ? pipe : FileHandle.nullDevice
    final class Box: @unchecked Sendable { var data = Data() }
    let box = Box(), exited = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in exited.signal() }   // waitUntilExit on another thread than run() can miss the end
    try p.run()
    DispatchQueue.global().async {
        box.data = pipe.fileHandleForReading.readDataToEndOfFile()
        exited.wait()
        done.signal()
    }
    if done.wait(timeout: .now() + timeout) == .timedOut {
        p.terminate()
        let pid = p.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { kill(pid, SIGKILL) }
        throw TimedOut()
    }
    return (p.terminationStatus, String(decoding: box.data, as: UTF8.self), box.data)
}

/// Run a command and return its exit status and combined output.
@discardableResult
func runCommand(_ executable: String, _ args: [String], cwd: URL? = nil, stderr: Bool = true) throws -> (status: Int32, output: String, data: Data) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = args
    if let cwd { p.currentDirectoryURL = cwd }
    var env = ProcessInfo.processInfo.environment
    env["GIT_TERMINAL_PROMPT"] = "0"   // never hang waiting for a password
    env["LC_ALL"] = "C"
    p.environment = env
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = stderr ? pipe : FileHandle.nullDevice
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self), data)
}

/// `diskutil info -plist <target>` as a dictionary (target: mount point or device such as disk4).
/// Gives up after 10 s (a drive that vanished uncleanly can make diskutil hang): then nil, and the
/// timeouts in a row are counted per target (a busy drive can be slow to answer once; only repeated
/// timeouts suggest it really dropped off).
nonisolated(unsafe) var timeoutsInARow = [String: Int]()
let notRespondingLock = NSLock()
/// Mount points that timed out at least twice in a row and whose disk is really gone. Slow answers alone
/// prove nothing: a busy or sleeping drive gives them too.
func notRespondingTargets() -> [String] {
    notRespondingLock.lock(); let slow = timeoutsInARow.filter { $0.value >= 2 }.map(\.key); notRespondingLock.unlock()
    return slow.filter { $0.hasPrefix("/Volumes/") && !diskPresent(mount: $0) }.sorted()
}

/// Whether macOS still has the disk behind a mount point: it is in the mount table and its device exists.
/// Asks the kernel only (MNT_NOWAIT), never the drive, so it cannot hang.
func diskPresent(mount: String) -> Bool {
    guard let table = mountTable() else { return true }
    guard let m = table.first(where: { $0.mount == mount }) else { return false }
    return !m.device.hasPrefix("/dev/") || access(m.device, F_OK) == 0
}

/// The kernel's mount table; nil when it cannot be read. Never asks the drives, so it cannot hang.
func mountTable() -> [(mount: String, device: String, flags: UInt32)]? {
    let n = getfsstat(nil, 0, MNT_NOWAIT)
    guard n > 0 else { return nil }
    var table = Array(repeating: statfs(), count: Int(n) + 8)
    let got = getfsstat(&table, Int32(table.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
    guard got > 0 else { return nil }
    func text<T>(_ t: T) -> String { withUnsafeBytes(of: t) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
    return table.prefix(Int(got)).map { (text($0.f_mntonname), text($0.f_mntfromname), $0.f_flags) }
}

func diskutilInfo(_ target: String) -> [String: Any]? {
    let r: (status: Int32, output: String, data: Data)
    do { r = try runCommand("/usr/sbin/diskutil", ["info", "-plist", target], timeout: 10, stderr: false) }
    catch is TimedOut { notRespondingLock.lock(); timeoutsInARow[target, default: 0] += 1; notRespondingLock.unlock(); return nil }
    catch { return nil }
    notRespondingLock.lock(); timeoutsInARow[target] = nil; notRespondingLock.unlock()
    guard r.status == 0 else { return nil }
    return try? PropertyListSerialization.propertyList(from: r.data, format: nil) as? [String: Any]
}

/// Add a line to a history file, creating it when it does not exist. If it exists but cannot be opened (e.g. it
/// belongs to another account), this fails: it must never be replaced by the new line.
func appendLine(_ line: Data, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o666)
    guard fd >= 0 else { throw AppError("Cannot write \(url.path): \(String(cString: strerror(errno)))") }
    let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try h.write(contentsOf: line)
    try h.close()
}

func isoString(_ d: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f.string(from: d)
}
func isoNow() -> String { isoString(Date()) }
func isoDate(_ s: String) -> Date? { ISO8601DateFormatter().date(from: s) }

/// One JSON style for every file in data/: snake_case keys, sorted, pretty — stable, readable diffs in git.
enum JSON {
    static func encoder(pretty: Bool = true) -> JSONEncoder {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        e.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return e
    }
    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }
    static func string<T: Encodable>(_ v: T, pretty: Bool = false) throws -> String {
        String(decoding: try encoder(pretty: pretty).encode(v), as: UTF8.self)
    }
}
