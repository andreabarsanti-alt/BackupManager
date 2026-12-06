import Foundation

// MARK: - SMART (smartmontools, optional)

/// SMART details from `smartctl`, when smartmontools is installed and the connection passes SMART through
/// (usually not over USB on macOS). `available == false` explains why in `reason`.
struct SmartDetails: Codable {
    var available: Bool
    var reason: String?
    var passed: Bool?
    var kind: String?                 // "ata" or "nvme"
    var model: String?                // the disk's own identity, as SMART reports it
    var serial: String?
    var firmware: String?
    var powerOnHours: Int64?
    var powerCycles: Int64?
    var temperatureC: Int64?
    // HDD / SATA
    var reallocatedSectors: Int64?    // attribute 5
    var pendingSectors: Int64?        // 197
    var uncorrectableSectors: Int64?  // 198
    var crcErrors: Int64?             // 199: cable / interface errors
    var loadCycles: Int64?            // 193
    var startStops: Int64?            // 4
    // SSD / NVMe
    var percentUsed: Int64?
    var availableSparePercent: Int64?
    var mediaErrors: Int64?
    var dataWrittenBytes: Int64?
    var unsafeShutdowns: Int64?
}

enum Smart {
    static var tool: String? {
        ["/opt/homebrew/sbin/smartctl", "/opt/homebrew/bin/smartctl", "/usr/local/sbin/smartctl", "/usr/local/bin/smartctl"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func read(device: String) -> SmartDetails {
        guard let tool else { return SmartDetails(available: false, reason: "smartmontools not installed") }
        guard let r = try? runCommand(tool, ["-j", "-a", "/dev/" + device], stderr: false),
              let j = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any]
        else { return SmartDetails(available: false, reason: "smartctl gave no answer") }
        func path(_ keys: String...) -> Any? {
            var cur: Any? = j
            for k in keys { cur = (cur as? [String: Any])?[k] }
            return cur
        }
        func int(_ v: Any?) -> Int64? { (v as? NSNumber)?.int64Value }
        let status = path("smart_status", "passed") as? Bool
        let attrs = (path("ata_smart_attributes", "table") as? [[String: Any]]) ?? []
        let nvme = path("nvme_smart_health_information_log") as? [String: Any]
        if status == nil && attrs.isEmpty && nvme == nil {
            let msgs = (path("smartctl", "messages") as? [[String: Any]])?.compactMap { $0["string"] as? String } ?? []
            return SmartDetails(available: false, reason: msgs.first ?? "SMART not available through this connection")
        }
        func attr(_ id: Int) -> Int64? {
            attrs.first { ($0["id"] as? NSNumber)?.intValue == id }.flatMap { int(($0["raw"] as? [String: Any])?["value"]) }
        }
        var d = SmartDetails(available: true, passed: status, kind: nvme != nil ? "nvme" : "ata",
                             powerOnHours: int(path("power_on_time", "hours")), powerCycles: int(path("power_cycle_count")),
                             temperatureC: int(path("temperature", "current")))
        d.model = path("model_name") as? String; d.serial = path("serial_number") as? String
        d.firmware = path("firmware_version") as? String
        if let n = nvme {
            d.percentUsed = int(n["percentage_used"]); d.availableSparePercent = int(n["available_spare"])
            d.mediaErrors = int(n["media_errors"]); d.unsafeShutdowns = int(n["unsafe_shutdowns"])
            d.dataWrittenBytes = int(n["data_units_written"]).map { $0 * 512_000 }
        } else {
            d.reallocatedSectors = attr(5); d.pendingSectors = attr(197); d.uncorrectableSectors = attr(198)
            d.crcErrors = attr(199); d.loadCycles = attr(193); d.startStops = attr(4)
        }
        return d
    }
}

// MARK: - System log

/// Disk-related kernel errors in the macOS log, e.g. "disk4s2: I/O error".
struct LogSummary: Codable {
    var since: String
    var count: Int
    var lines: [String]               // at most 20
}

enum SystemLog {
    /// What the kernel said about disks and USB in the last few minutes (to explain why a run stopped).
    static func recent(minutes: Int = 5) -> [String] {
        let words = ["I/O error", "pipe stalled", "timeout", "will be reset", "reset completed", "terminateDevice", "not responding", "removed disk"]
            .map { "eventMessage CONTAINS[c] \"\($0)\"" }.joined(separator: " OR ")
        // "timeout" alone also matches Wi-Fi and other drivers: keep only USB, storage and disk messages.
        let about = ["USB", "SCSI", "disk", "IOBlockStorage", "apfs", "hfs"].map { "eventMessage CONTAINS \"\($0)\" OR sender CONTAINS \"\($0)\"" }.joined(separator: " OR ")
        let pred = "(process == \"kernel\" OR process == \"diskarbitrationd\") AND (\(words)) AND (\(about)) AND NOT eventMessage CONTAINS \"wlan\""
        guard let out = try? runCommand("/usr/bin/log", ["show", "--style", "compact", "--last", "\(minutes)m", "--predicate", pred], timeout: 60, stderr: false).output
        else { return [] }
        return Array(out.split(separator: "\n").map(String.init).filter { $0.first?.isNumber == true }.suffix(30))
    }

    static let phrases = ["I/O error", "media error", "unrecoverable", "not responding", "timed out", "read error", "write error"]

    static func read(device: String, since: Date) -> LogSummary {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let words = phrases.map { "eventMessage CONTAINS[c] \"\($0)\"" }.joined(separator: " OR ")
        let pred = "process == \"kernel\" AND eventMessage MATCHES[c] \".*\\\\b\(device)(s[0-9]+)*\\\\b.*\" AND (\(words))"
        let out = (try? runCommand("/usr/bin/log", ["show", "--style", "compact", "--start", df.string(from: since), "--predicate", pred], stderr: false))?.output ?? ""
        let lines = out.split(separator: "\n").map(String.init).filter { $0.first?.isNumber == true }
        return LogSummary(since: isoString(since), count: lines.count, lines: Array(lines.suffix(20)))
    }
}

// MARK: - Checks the user starts

/// One finished (or paused) check, appended to data/checks/<disk id>.jsonl.
struct Check: Codable {
    var type: String                  // "fsck", "speed", "surface", "checksum"
    var startedAt: String
    var finishedAt: String
    var status: String                // fsck: ok | problems | failed; speed: ok | failed; surface: complete | paused | failed
    var summary: String
    var device: String
    var volumeUuid: String?
    var volumeName: String?
    var output: String?               // fsck: diskutil's report
    var speed: SpeedResult?
    var surface: SurfaceState?
    var checksum: ChecksumState? = nil
}

struct SpeedResult: Codable {
    struct Zone: Codable { var atPercent: Int; var mbps: Double }
    var zones: [Zone]                 // sequential read at several places on the disk (outer → inner)
    var randomSamples: Int
    var randomMsAvg: Double
    var randomMsP90: Double
}

/// Progress and findings of a surface read; also the live state file the root helper writes.
struct SurfaceState: Codable {
    struct Region: Codable { var offset: Int64; var length: Int64; var ms: Double? }
    var device: String
    var sizeBytes: Int64
    var bytesDone: Int64
    var seconds: Double
    var unreadable: [Region]          // 1 MiB regions that could not be read
    var slow: [Region]                // chunks far slower than usual (at most 200 kept)
    var zones: [Double?]              // MB/s per 1 % of the disk (100 entries)
    var status: String                // running | paused | complete | failed | interrupted
    var message: String?
    var pid: Int32?
    var startedAt: String?
    var updatedAt: String
    var recorded: Bool?               // the app has recorded this pause in data/checks
    var percent: Double { sizeBytes > 0 ? Double(bytesDone) / Double(sizeBytes) * 100 : 0 }
    var mbps: Double { seconds > 0 ? Double(bytesDone) / seconds / 1e6 : 0 }
}

/// Raw, read-only tests of a whole disk through /dev/rdiskN, run inside the app.
/// The device is opened read-only by Apple's /usr/libexec/authopen, which asks for an admin password
/// and passes the open file back; no code of this app runs as root.
enum RawTest {
    static let chunk = 8 << 20        // 8 MiB per read

    /// Open /dev/rdisk<N> read-only through authopen. Blocks while the password dialog is shown.
    static func open(device: String) throws -> Int32 {
        guard device.range(of: "^disk[0-9]+$", options: .regularExpression) != nil else { throw AppError("Bad device \(device).") }
        var sv: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0 else { throw AppError("Cannot create a socket.") }
        defer { close(sv[0]) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/libexec/authopen")
        p.arguments = ["-stdoutpipe", "/dev/r" + device]
        p.standardOutput = FileHandle(fileDescriptor: sv[1], closeOnDealloc: true)
        let err = Pipe()
        p.standardError = err
        try p.run()
        close(sv[1])
        // Receive the file descriptor (SCM_RIGHTS).
        var byte: UInt8 = 0
        var fd: Int32 = -1
        let ctrlLen = MemoryLayout<cmsghdr>.size + MemoryLayout<Int32>.size + 8
        let ctrl = UnsafeMutableRawPointer.allocate(byteCount: ctrlLen, alignment: 8)
        defer { ctrl.deallocate() }
        withUnsafeMutablePointer(to: &byte) { bp in
            var iov = iovec(iov_base: bp, iov_len: 1)
            withUnsafeMutablePointer(to: &iov) { iovp in
                var msg = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: iovp, msg_iovlen: 1,
                                 msg_control: ctrl, msg_controllen: socklen_t(ctrlLen), msg_flags: 0)
                if recvmsg(sv[0], &msg, 0) > 0, msg.msg_controllen >= MemoryLayout<cmsghdr>.size {
                    let h = ctrl.assumingMemoryBound(to: cmsghdr.self).pointee
                    if h.cmsg_level == SOL_SOCKET && h.cmsg_type == SCM_RIGHTS {
                        fd = ctrl.advanced(by: MemoryLayout<cmsghdr>.size).assumingMemoryBound(to: Int32.self).pointee
                    }
                }
            }
        }
        p.waitUntilExit()
        if fd >= 0 { return fd }
        let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if p.terminationStatus != 0 && (msg.isEmpty || msg.localizedCaseInsensitiveContains("cancel") || msg.contains("-60006")) { throw AppError("Cancelled.") }
        var m = "Cannot open /dev/r\(device)" + (msg.isEmpty ? "." : ": \(msg)")
        if msg.localizedCaseInsensitiveContains("not permitted") {
            m += " macOS privacy protection blocks reading the raw disk: in System Settings → Privacy & Security → Full Disk Access, turn on Backup Manager, then quit and reopen the app."
        }
        throw AppError(m)
    }

    static func alignedBuffer(_ size: Int) -> UnsafeMutableRawPointer {
        var p: UnsafeMutableRawPointer?
        posix_memalign(&p, 4096, size)
        return p!
    }

    static func deviceSize(_ fd: Int32) -> Int64 {
        var blockSize: UInt32 = 0, blocks: UInt64 = 0
        _ = ioctl(fd, 0x40046418, &blockSize)   // DKIOCGETBLOCKSIZE
        _ = ioctl(fd, 0x40086419, &blocks)      // DKIOCGETBLOCKCOUNT
        return Int64(blockSize) * Int64(blocks)
    }

    static func write<T: Encodable>(_ v: T, _ path: String) {
        guard let d = try? JSON.encoder().encode(v) else { return }
        try? d.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    /// Sequential reads of 256 MiB at 5 places, then 300 random 4 KiB reads across the disk.
    static func speed(fd: Int32, progress: (Double) -> Void) -> SpeedResult {
        let size = deviceSize(fd)
        let buf = alignedBuffer(chunk)
        defer { free(buf) }
        var zones: [SpeedResult.Zone] = []
        progress(0)
        for pct in [0, 25, 50, 75, 95] {
            var off = (size * Int64(pct) / 100) & ~Int64(chunk - 1)
            let end = min(size, off + 256 << 20)
            let t = Date()
            var got: Int64 = 0
            while off < end {
                let n = pread(fd, buf, min(chunk, Int(end - off)), off)
                if n <= 0 { break }
                got += Int64(n); off += Int64(n)
                progress((Double(zones.count) + Double(got) / Double(256 << 20)) * 0.15)
            }
            let s = Date().timeIntervalSince(t)
            zones.append(.init(atPercent: pct, mbps: s > 0 ? (Double(got) / s / 1e6 * 10).rounded() / 10 : 0))
        }
        var times: [Double] = []
        for i in 0..<300 {
            if i % 30 == 0 { progress(0.75 + Double(i) / 300 * 0.25) }
            let off = Int64.random(in: 0..<(size / 4096)) * 4096
            let t = Date()
            if pread(fd, buf, 4096, off) == 4096 { times.append(Date().timeIntervalSince(t) * 1000) }
        }
        times.sort()
        return SpeedResult(zones: zones, randomSamples: times.count,
                           randomMsAvg: times.isEmpty ? 0 : (times.reduce(0, +) / Double(times.count) * 100).rounded() / 100,
                           randomMsP90: times.isEmpty ? 0 : (times[min(times.count - 1, times.count * 9 / 10)] * 100).rounded() / 100)
    }

    /// Read every byte of the disk once, continuing from `st.bytesDone`. Returns when done,
    /// when `shouldStop()` is true (paused), on disconnection or on too many errors.
    static func surface(fd: Int32, device: String, state st: inout SurfaceState,
                        shouldStop: () -> Bool, save: (SurfaceState) -> Void) {
        let size = deviceSize(fd)
        if st.sizeBytes != 0 && st.sizeBytes != size {
            st.status = "failed"; st.message = "This is not the same disk (size differs)."; return
        }
        st.sizeBytes = size; st.device = device; st.status = "running"; st.message = nil; st.recorded = nil
        if st.startedAt == nil { st.startedAt = isoNow() }
        let buf = alignedBuffer(chunk)
        defer { free(buf) }
        var zoneBytes = [Double](repeating: 0, count: 100), zoneSecs = [Double](repeating: 0, count: 100)
        var recent: [Double] = []                         // recent chunk times, for "slow" detection
        var lastSave = Date(), consecutiveErrors = 0
        save(st)
        while st.bytesDone < size {
            if shouldStop() { st.status = "paused"; break }
            let off = st.bytesDone
            let len = Int(min(Int64(chunk), size - off))
            let t = Date()
            let n = pread(fd, buf, len, off)
            let secs = Date().timeIntervalSince(t)
            if n == len {
                consecutiveErrors = 0
                let z = min(99, Int(off * 100 / size))
                zoneBytes[z] += Double(n); zoneSecs[z] += secs
                st.zones[z] = zoneSecs[z] > 0 ? (zoneBytes[z] / zoneSecs[z] / 1e6 * 10).rounded() / 10 : nil
                if recent.count >= 20 {
                    let median = recent.sorted()[recent.count / 2]
                    if secs > max(1.0, median * 10), st.slow.count < 200 {
                        st.slow.append(.init(offset: off, length: Int64(len), ms: (secs * 1000).rounded()))
                    }
                }
                recent.append(secs); if recent.count > 200 { recent.removeFirst() }
            } else {
                let e = errno
                // The disk went away: stop without blaming the disk.
                if e == ENXIO || e == ENODEV || access("/dev/" + device, F_OK) != 0 {
                    st.status = "interrupted"; st.message = "The drive was disconnected."; break
                }
                // Narrow the error down to 1 MiB regions.
                var sub = off
                while sub < off + Int64(len) {
                    let sl = Int(min(Int64(1 << 20), off + Int64(len) - sub))
                    if pread(fd, buf, sl, sub) != sl { st.unreadable.append(.init(offset: sub, length: Int64(sl), ms: nil)) }
                    sub += Int64(sl)
                }
                consecutiveErrors += 1
                if consecutiveErrors >= 32 {
                    st.status = "failed"; st.message = "Too many unreadable regions in a row; stopped."; st.bytesDone += Int64(len); break
                }
            }
            st.bytesDone += Int64(len)
            st.seconds += secs
            if Date().timeIntervalSince(lastSave) > 2 { st.updatedAt = isoNow(); save(st); lastSave = Date() }
        }
        if st.status == "running" { st.status = "complete" }
        st.updatedAt = isoNow()
    }
}
