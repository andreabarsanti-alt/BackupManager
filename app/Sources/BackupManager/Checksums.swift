import Foundation
import CryptoKit

/// Checksum verification: a SHA-256 fingerprint of every file in a volume's last file list.
///
///   data/checksums/<volume UUID>.tsv     path ⇥ size ⇥ mtime ⇥ sha256 ⇥ checked   (sorted by path)
///
/// The first run records a baseline; later runs compare. A file whose size and date are unchanged but
/// whose content differs has changed silently (corruption): it is reported and its old fingerprint kept.
/// A file with a new size or date was edited: it simply gets a new fingerprint. Runs are resumable:
/// the checksum file is rewritten as the run goes, and the position is kept in the jobs folder.

struct ChecksumEntry {
    var path: String
    var size: Int64
    var mtime: Int64
    var sha256: String
    var checked: Int64        // when last read and confirmed (seconds since 1970)
}

struct ChecksumProblem: Codable {
    var path: String
    var size: Int64
    var mtime: Int64
    var expected: String?     // mismatch: the earlier fingerprint
    var got: String?          // mismatch: what was read now
    var error: String?        // unreadable: why
}

/// Progress and findings of one run; also the resumable state in the jobs folder.
struct ChecksumState: Codable {
    var volume: String
    var volumeName: String
    var device: String
    var startedAt: String
    var updatedAt: String
    var status: String                    // running | paused | complete | failed | interrupted
    var message: String?
    var index: Int                        // next file of the list to read
    var filesTotal: Int
    var bytesTotal: Int64
    var filesDone = 0
    var bytesDone: Int64 = 0
    var seconds: Double = 0
    var verified = Tally()                // same fingerprint as before
    var baseline = Tally()                // first fingerprint (new or edited files)
    var mismatches: [ChecksumProblem] = []    // content changed, size and date not (≤ 500 kept, count in mismatchCount)
    var mismatchCount = 0
    var unreadable: [ChecksumProblem] = []    // ≤ 500 kept, count in unreadableCount
    var unreadableCount = 0
    var missing = 0                       // in the list but no longer on the volume
    var recorded: Bool? = nil
}

extension Database {
    private var checksumsDir: URL { dir.appendingPathComponent("checksums") }

    func checksums(_ uuid: String) -> [String: ChecksumEntry] { Self.sums(checksumsDir.appendingPathComponent("\(uuid).tsv")) }

    static func sums(_ url: URL) -> [String: ChecksumEntry] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var out: [String: ChecksumEntry] = [:]
        for line in text.split(separator: "\n").dropFirst() {
            let c = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard c.count >= 5 else { continue }
            let p = Scanner.unescape(c[0])
            out[p] = ChecksumEntry(path: p, size: Int64(c[1]) ?? 0, mtime: Int64(c[2]) ?? 0, sha256: String(c[3]), checked: Int64(c[4]) ?? 0)
        }
        return out
    }

    func saveChecksums(_ uuid: String, _ entries: [String: ChecksumEntry]) throws {
        lock.lock(); defer { lock.unlock() }
        try FileManager.default.createDirectory(at: checksumsDir, withIntermediateDirectories: true)
        try Self.saveSums(entries, checksumsDir.appendingPathComponent("\(uuid).tsv"))
    }

    static func saveSums(_ entries: [String: ChecksumEntry], _ url: URL) throws {
        var s = "path\tsize\tmtime\tsha256\tchecked\n"
        for e in entries.values.sorted(by: { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }) {
            s += "\(Scanner.escape(e.path))\t\(e.size)\t\(e.mtime)\t\(e.sha256)\t\(e.checked)\n"
        }
        try Data(s.utf8).write(to: url, options: .atomic)
    }

    func checksumStamp(_ uuid: String) -> Double {
        ((try? FileManager.default.attributesOfItem(atPath: checksumsDir.appendingPathComponent("\(uuid).tsv").path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
    }

    func hasChecksums(_ uuid: String) -> Bool {
        FileManager.default.fileExists(atPath: checksumsDir.appendingPathComponent("\(uuid).tsv").path)
    }

    func forgetChecksums(_ uuid: String) {
        try? FileManager.default.removeItem(at: checksumsDir.appendingPathComponent("\(uuid).tsv"))
    }
}

struct ReadError: LocalizedError {
    let code: Int32
    var errorDescription: String? { String(cString: strerror(code)) }
    /// The drive went away (not a problem with the file).
    var isDisconnect: Bool { code == ENXIO || code == ENODEV }
}

enum Checksummer {
    static let chunk = 8 << 20

    /// SHA-256 of one file, read with the cache bypassed. `shouldStop` is checked between chunks.
    static func sha256(_ path: String, buffer: UnsafeMutableRawPointer, shouldStop: () -> Bool, progress: (Int) -> Void) throws -> String? {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw ReadError(code: errno) }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        var h = SHA256()
        while true {
            if shouldStop() { return nil }
            let n = read(fd, buffer, chunk)
            if n < 0 { throw ReadError(code: errno) }
            if n == 0 { break }
            h.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: n))
            progress(n)
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Continue a run from `state.index` over `files` (the volume's file list, sorted by path).
    /// `entries` is updated in place; `save` is called every minute and at the end.
    static func run(mount: String, files: [FileEntry], entries: inout [String: ChecksumEntry], state st: inout ChecksumState,
                    shouldStop: () -> Bool, progress: (ChecksumState) -> Void, save: (ChecksumState, [String: ChecksumEntry]) -> Void) {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 4096)
        defer { buffer.deallocate() }
        st.status = "running"; st.message = nil; st.recorded = nil
        // Files that only failed because the drive vanished (older runs counted them as unreadable): read them again.
        let lost = st.unreadable.filter { ($0.error ?? "").contains("not configured") || ($0.error ?? "").contains("No such device") }
        var retry = lost.compactMap { p in files.firstIndex { $0.path == p.path } }
        if !lost.isEmpty {
            st.unreadable.removeAll { p in lost.contains { $0.path == p.path } }
            st.unreadableCount = max(0, st.unreadableCount - lost.count)
            st.filesDone = max(0, st.filesDone - retry.count)
        }
        var lastSave = Date(), lastProgress = Date.distantPast
        let root = mount.hasSuffix("/") ? mount : mount + "/"
        while st.index < files.count || !retry.isEmpty {
            if shouldStop() { st.status = "paused"; break }
            if !FileManager.default.fileExists(atPath: mount) || access("/dev/" + st.device, F_OK) != 0 {
                st.status = "interrupted"; st.message = "The drive was disconnected."; break
            }
            let fromRetry = !retry.isEmpty
            let f = files[fromRetry ? retry[0] : st.index]
            let path = root + f.path
            let t = Date()
            var stopped = false
            do {
                if let sha = try sha256(path, buffer: buffer, shouldStop: shouldStop, progress: { n in
                    st.bytesDone += Int64(n)
                    if Date().timeIntervalSince(lastProgress) > 1 { lastProgress = Date(); progress(st) }
                }) {
                    let now = Int64(Date().timeIntervalSince1970)
                    if let old = entries[f.path], old.size == f.size, old.mtime == f.mtime {
                        if old.sha256 == sha { st.verified.add(f.size); entries[f.path]?.checked = now }
                        else {
                            st.mismatchCount += 1
                            if st.mismatches.count < 500 { st.mismatches.append(ChecksumProblem(path: f.path, size: f.size, mtime: f.mtime, expected: old.sha256, got: sha)) }
                        }
                    } else {
                        st.baseline.add(f.size)
                        entries[f.path] = ChecksumEntry(path: f.path, size: f.size, mtime: f.mtime, sha256: sha, checked: now)
                    }
                } else { stopped = true }
            } catch {
                // The drive went away mid-read: stop here (this file is read again on resume).
                if (error as? ReadError)?.isDisconnect == true || !FileManager.default.fileExists(atPath: mount) || access("/dev/" + st.device, F_OK) != 0 {
                    st.seconds += Date().timeIntervalSince(t)
                    st.status = "interrupted"; st.message = "The drive was disconnected."; break
                }
                if !FileManager.default.fileExists(atPath: path) { st.missing += 1 }
                else {
                    st.unreadableCount += 1
                    if st.unreadable.count < 500 { st.unreadable.append(ChecksumProblem(path: f.path, size: f.size, mtime: f.mtime, error: error.localizedDescription)) }
                }
            }
            st.seconds += Date().timeIntervalSince(t)
            if stopped { st.status = "paused"; break }     // resume re-reads this file from the start
            if fromRetry { retry.removeFirst() } else { st.index += 1 }
            st.filesDone += 1
            if Date().timeIntervalSince(lastSave) > 60 { st.updatedAt = isoNow(); save(st, entries); lastSave = Date() }
        }
        if st.status == "running" { st.status = "complete" }
        st.updatedAt = isoNow()
        save(st, entries)
    }

    static func summary(_ st: ChecksumState) -> String {
        let problems = [st.mismatchCount > 0 ? "\(st.mismatchCount) changed without a new date" : nil,
                        st.unreadableCount > 0 ? "\(st.unreadableCount) unreadable" : nil,
                        st.missing > 0 ? "\(st.missing) no longer on the volume (rescan)" : nil].compactMap { $0 }
        let body = "\(st.verified.files) verified, \(st.baseline.files) new fingerprints" + (problems.isEmpty ? ", no problems" : ", " + problems.joined(separator: ", "))
        switch st.status {
        case "complete": return "\(st.volumeName): \(body)"
        default: return String(format: "%@: paused at %.1f %%: %@", st.volumeName,
                               st.bytesTotal > 0 ? Double(st.bytesDone) / Double(st.bytesTotal) * 100 : 0, body)
        }
    }
}
