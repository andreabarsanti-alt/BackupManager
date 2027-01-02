import Foundation
import AppKit

/// The page calls `api(method, path, body)` through the WebView bridge; this routes it.
/// The app is a front end over the database in data/ (see Database.swift).
///
///   GET    /api/drives                     every recorded disk (records, readings, checks), connected disks, running checks
///   POST   /api/read                       {device} read one connected disk, or {} for all connected disks
///   POST   /api/disks/<id>/edit            {label, location, purchase_date, notes}
///   POST   /api/disks/<id>/symptoms        {date, text}     DELETE /api/disks/<id>/symptoms/<index>
///   POST   /api/disks/<id>/fsck            {volume}  filesystem check of one volume (diskutil verifyVolume)
///   POST   /api/disks/<id>/speed           raw speed test (admin password, via authopen)
///   POST   /api/disks/<id>/surface         {action: start | resume | pause}  full surface read (admin password, via authopen)
///   DELETE /api/disks/<id>                 forget a disk, its readings and checks
///   GET    /api/content                    every volume with its last content scan
///   GET    /api/volumes/<uuid>/folder/<path…>   one folder: totals, subfolders, files directly inside
///   GET    /api/volumes/<uuid>/largest     the 100 largest files     GET /api/volumes/<uuid>/scans  scan history
///   POST   /api/volumes/<uuid>/role        {role: none | primary | copy, backup}
///   POST   /api/volumes/<uuid>/obsolete    {obsolete: true | false}  the volume no longer exists (reformatted or replaced)
///   DELETE /api/volumes/<uuid>             remove an obsolete volume from the record for good (the drive's checks stay)
///   POST   /api/volumes/<uuid>/checksum    {action: start | resume | pause}  SHA-256 of every file of the last scan
///   POST   /api/volumes/<uuid>/scan        list every file (read-only)    POST /api/volumes/<uuid>/stop
///   GET    /api/volumes/<uuid>/empty       its empty folders, looked for now    POST {paths}: move these to the Trash if still empty
///   GET    /api/volumes/<uuid>/caches      what Final Cut and iMovie can make again, looked at now    POST {paths}: move these to the Trash
///   GET    /api/search/<words>             files whose path contains all words, across volumes
///   GET    /api/backups                    backups (primary + copies) with comparison summaries, suggestions, volumes
///   GET    /api/backups/<id>/compare/<copy uuid>   full comparison     POST /api/backups {name, primary, copies, replacing}
///   DELETE /api/backups/<id>             POST /api/backups/<id>/rename {name}
///   GET    /api/backups/<id>/jobs/<copy uuid>      FreeFileSync jobs to complete the copy
///   POST   /api/backups/<id>/jobs/<copy uuid>      {kind, reveal}  write the job and open it in FreeFileSync (or show it in Finder)
///   GET    /api/super/folder/<path…>       all scanned volumes merged by path: one folder {copies: all|1|2|3+}
///   GET    /api/super/search               {q, copies}: files whose path contains every word
///   GET    /api/copies                     {copies: 1|2|3+} files by number of copies; for 3+ what can be deleted
///   GET    /api/changes                    {fresh?} volume → changed since its last scan, or not (connected ones are looked at now)
///   GET    /api/duplicates                 {drive?} files more than once on the same physical drive: all drives, or one with its files
///   POST   /api/duplicates/job             {drive, picks: [{group, from: [position]}], reveal} write one job removing the duplicates from all the folders chosen, open it
///   POST   /api/finder                     {volume, path} show a file or folder in Finder
///   POST   /api/copies/job                 {list, reveal} write a FreeFileSync job deleting one target's files, open it
///   POST   /api/folders/<id>/job           {elsewhere, reveal} FreeFileSync job copying a Mac folder's missing files
///   GET    /api/moves                      moves under way, and the backups that can take one (Moves.swift)
///   GET    /api/moves/trash                the Trash of each connected volume, by account
///   POST   /api/moves/preview              {moves: [{source, dest, folders}], trash} what a draft would do (records nothing)
///   POST   /api/moves                      the same body: start them    POST /api/moves/look  look at their files on the connected drives
///   POST   /api/moves/<id>/job             {volume, reveal} FreeFileSync job: copy to a destination, or delete from a source
///   POST   /api/moves/<id>/check           {volume} SHA-256 of its files there    POST …/pause {volume}    POST …/drop  leave out files with a problem
///   DELETE /api/moves/<id>                 forget a move (files stay where they are)
///   GET    /api/layout                     the Super drive's rules, moved folders and your own folders
///   POST   /api/layout                     {op: rules {rules} | move|merge {path,to} | rename {path,name} | mkdir|rmdir {path} | unmove {from} | clear}
///   POST   /api/layout/preview             {rules} → what these rules would change, nothing saved
///   GET    /api/folders                    Mac folders to back up, with backup status
///   POST   /api/folders/add                folder picker; DELETE /api/folders/<id> removes from the list (files untouched)
///   GET    /api/folders/<id>/status        files with / without a copy on a drive    (scan: POST /api/volumes/<id>/scan)
///   GET    /api/update                     newer release? (git tags v* on the code repo)   POST /api/open {url} opens a GitHub page
///   GET    /api/git                        data repo sync status
///   POST   /api/sync                       commit, pull, push
///   POST   /api/merge                      after a conflict: merge GitHub's data, combining both sides, and push
///   POST   /api/restore                    replace the data with GitHub's (unsynced commits kept under refs/backup/)
final class API {
    let db: Database
    var git: Git { Git(root: db.root) }
    var onChange: (() -> Void)?
    var autoSync: AutoSync?                            // only in the app, not from the command line

    private var jobs: [String: JobView] = [:]          // key: disk id
    private let jobsLock = NSLock()
    var isBusy: Bool { jobsLock.lock(); defer { jobsLock.unlock() }; return !jobs.isEmpty }
    /// Whether a background job (scan, check) is running; the command line waits on it. Its last error, if any, is taken.
    func waitForJobs() -> String? {
        while true {
            jobsLock.lock(); let n = jobs.count, e = lastError; jobsLock.unlock()
            if n == 0 { jobsLock.lock(); lastError = nil; jobsLock.unlock(); return e }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    /// Volumes whose files are being listed now.
    func scanningVolumes() -> Set<String> {
        jobsLock.lock(); defer { jobsLock.unlock() }
        return Set(jobs.values.filter { $0.type == "scan" && $0.measuring == nil }.compactMap(\.volumeUuid))
    }

    /// `recover`: record runs a crashed app left behind. Only the app itself does this; from the command line a
    /// run marked "running" may well be running in the open app.
    init(db: Database, recover: Bool = false) {
        self.db = db
        guard recover else { return }
        // A surface read the app could not pause (crash, power loss): record it as interrupted, resumable.
        for id in db.disks().keys {
            if var st = surfaceState(id), st.recorded != true {
                if st.status == "running" { st.status = "interrupted"; st.message = "The app stopped during the read." }
                recordSurface(id, st)
            }
        }
        // Same for a checksum run.
        for uuid in db.volumes().keys {
            if var st = checksumState(uuid), st.recorded != true, st.status == "running" {
                st.status = "interrupted"; st.message = "The app stopped during the run."
                recordChecksum(uuid, st)
            }
        }
    }

    struct DiskView: Encodable {
        var disk: DiskRecord
        var volumes: [VolumeRecord]
        var readings: [Reading]          // oldest first
        var checks: [Check]              // oldest first
        var surfacePending: SurfaceState? // paused or interrupted surface read that can be resumed
        var checksumPending: [ChecksumState] // paused checksum runs, per volume
        var checksumsKnown: [String: Bool]   // volume UUID → has a checksum baseline
        var connectedAs: String?         // whole-disk device when connected now
    }
    struct ConnectedView: Encodable {
        var snapshot: DiskSnapshot
        var diskId: String?
    }
    struct JobView: Encodable {
        var diskId: String
        var type: String                 // fsck | speed | surface
        var startedAt: String
        var detail: String
        var volumeUuid: String? = nil
        var scanFiles: Int? = nil        // files listed so far (content scan)
        var progress: Double? = nil      // 0…1 when the check reports it (speed test, surface read)
        var surface: SurfaceState? = nil
        var checksum: ChecksumState? = nil
        var measuring: Int? = nil        // a scan already saved, now measuring what it did not list: items so far
    }
    struct HiddenTrash: Encodable { var uuid: String; var name: String; var blocked: String? }   // blocked: why not to reconnect now
    struct DrivesView: Encodable {
        var disks: [DiskView]
        var connected: [ConnectedView]
        var jobs: [JobView]
        var smartctl: Bool
        var now: String
        var lastError: String?           // a check that failed to start in the background
        var backups: [String: BackupRecord]
        var volumeLabels: [String: String]
        var notResponding: [String] = []  // volumes macOS does not answer about (diskutil timed out)
        var moving: [MoveRecord] = []     // moves between drives under way
        var hiddenTrash: [HiddenTrash] = []   // volumes whose Trash the Finder shows only after reconnecting them
        var readOnly: String? = nil       // the data folder, when this account cannot write there
    }

    /// Whether this account can write the data folder, its files and its git history.
    private var dataWritable: Bool {
        ["data", "data/disks.json", "data/readings", "data/checks", "data/files", "data/scans", ".git"].map { db.root.appendingPathComponent($0).path }
            .allSatisfy { !FileManager.default.fileExists(atPath: $0) || access($0, W_OK) == 0 }
    }

    func drivesView() -> DrivesView {
        let disks = db.disks(), vols = db.volumes()
        let snaps = Hardware.connected()
        Hardware.shown(snaps)
        let connected = snaps.map { ConnectedView(snapshot: $0, diskId: db.match($0, disks: disks, volumes: vols)) }
        let views = disks.values.map { d in
            DiskView(disk: d,
                     volumes: vols.values.filter { $0.diskId == d.id }.sorted { $0.name < $1.name },
                     readings: db.readings(d.id), checks: db.checks(d.id),
                     surfacePending: surfaceState(d.id).flatMap { ["paused", "interrupted"].contains($0.status) ? $0 : nil },
                     checksumPending: vols.values.filter { $0.diskId == d.id }.compactMap { checksumState($0.uuid) }.filter { ["paused", "interrupted"].contains($0.status) },
                     checksumsKnown: Dictionary(uniqueKeysWithValues: vols.values.filter { $0.diskId == d.id }.map { ($0.uuid, db.hasChecksums($0.uuid)) }),
                     connectedAs: connected.first { $0.diskId == d.id }?.snapshot.device)
        }.sorted { $0.disk.label.localizedStandardCompare($1.disk.label) == .orderedAscending }
        jobsLock.lock(); var js = Array(jobs.values); let err = lastError; lastError = nil; jobsLock.unlock()
        // Volumes macOS keeps failing to answer about, except those the app is reading right now (clearly alive).
        let reading = Set(js.filter { ["checksum", "surface", "scan", "speed", "fsck", "movecheck"].contains($0.type) }.map(\.diskId))
        let busyMounts = Set(connected.filter { $0.diskId.map(reading.contains) ?? false }.flatMap { $0.snapshot.volumes.map(\.mount) })
        let stuck = notRespondingTargets().filter { !busyMounts.contains($0) }
        for i in js.indices {
            if let st = js[i].surface, st.sizeBytes > 0 { js[i].progress = Double(st.bytesDone) / Double(st.sizeBytes) }
        }
        return DrivesView(disks: views, connected: connected, jobs: js, smartctl: Smart.tool != nil, now: isoNow(), lastError: err,
                          backups: db.backups(), volumeLabels: Dictionary(uniqueKeysWithValues: vols.keys.map { ($0, volumeLabel($0)) }), notResponding: stuck, moving: db.moves(), hiddenTrash: hiddenTrash(snaps, vols), readOnly: dataWritable ? nil : db.root.path)
    }

    // MARK: Trash the Finder does not show

    private func hiddenTrash(_ snaps: [DiskSnapshot], _ vols: [String: VolumeRecord]) -> [HiddenTrash] {
        let l = snaps.flatMap(\.volumes).filter { TrashFolder.hidden($0.mount) }
        guard !l.isEmpty else { return [] }
        let syncing = TrashFolder.jobRunning()
        return l.map { v in
            HiddenTrash(uuid: v.uuid, name: vols[v.uuid] == nil ? v.name : volumeLabel(v.uuid),
                        blocked: syncing ? "Close FreeFileSync first." : busy(v.uuid, vols) ? "A scan or check of this drive is running." : nil)
        }
    }

    private func busy(_ uuid: String, _ vols: [String: VolumeRecord]) -> Bool {
        jobsLock.lock(); defer { jobsLock.unlock() }
        return jobs.values.contains { $0.volumeUuid == uuid || $0.diskId == vols[uuid]?.diskId }
    }

    /// Asked for by the user: reconnect a volume so that the Finder shows its Trash.
    func reconnect(_ uuid: String) throws {
        let snaps = Hardware.connected()
        guard let v = snaps.flatMap(\.volumes).first(where: { $0.uuid == uuid }) else { throw AppError("Connect the drive first.") }
        guard let h = hiddenTrash(snaps, db.volumes()).first(where: { $0.uuid == uuid }) else { return }   // already done
        if let b = h.blocked { throw AppError(b) }
        defer { Hardware.invalidate() }
        try TrashFolder.reconnect(v.mount, uuid: uuid, name: h.name)
        Hardware.waitForVolume(uuid, timeout: 10)
    }

    // MARK: Read

    /// Read connected disks (all, or the one at `device`), record them and commit. Returns the disk ids.
    /// Collects only what macOS already knows (plus SMART and the system log); no check is started.
    func read(device: String?) throws -> [String] {
        let snaps = Hardware.connected(fresh: true).filter { device == nil || $0.device == device }
        guard !snaps.isEmpty else { throw AppError(device == nil ? "No external drive is connected." : "That drive is no longer connected.") }
        let ids = try snaps.map { try recordReading($0) }
        let names = db.disks()
        git.commitData("Read " + ids.map { names[$0]?.label ?? $0 }.joined(separator: ", "))
        return ids
    }

    /// Records one reading of a connected disk (no commit). Returns its disk id.
    private func recordReading(_ s: DiskSnapshot, after: String? = nil) throws -> String {
        let known = db.match(s, disks: db.disks(), volumes: db.volumes())
        // System log window: since this connection began (at most 24 h), and not before the previous reading.
        var since = Date().addingTimeInterval(-24 * 3600)
        if let m = s.volumes.compactMap({ $0.mountedAt.flatMap(isoDate) }).min(), m > since { since = m }
        if let id = known, let last = db.readings(id).last.flatMap({ isoDate($0.readAt) }), last > since { since = last }
        let smart = Smart.tool != nil ? Smart.read(device: s.device) : nil
        return try db.record(s, smart: smart, log: SystemLog.read(device: s.device, since: since), after: after)
    }

    // MARK: Checks

    private func setJob(_ id: String, _ j: JobView?) {
        jobsLock.lock(); jobs[id] = j; let long = jobs.values.contains { ["checksum", "surface", "scan", "speed", "fsck", "movecheck"].contains($0.type) }; jobsLock.unlock()
        Awake.hold(long)
        DispatchQueue.main.async { self.onChange?() }
    }

    private func connectedDevice(_ id: String) throws -> DiskSnapshot {
        let disks = db.disks(), vols = db.volumes()
        guard let s = Hardware.connected().first(where: { db.match($0, disks: disks, volumes: vols) == id })
        else { throw AppError("Connect the drive first.") }
        jobsLock.lock(); let busy = jobs[id]; jobsLock.unlock()
        if let busy { throw AppError("A \(busy.type) check is already running on this drive.") }
        return s
    }

    private func finish(_ id: String, _ c: Check) {
        try? db.addCheck(id, c)
        let name = ["fsck": "Filesystem check", "speed": "Speed test", "surface": "Surface read", "checksum": "Checksums"][c.type] ?? c.type
        // The check may have changed what a reading shows (I/O errors, log messages, SMART), so read the drive too. Not after
        // a pause: the app may be quitting, or the drive is gone.
        if c.status != "paused" {
            let disks = db.disks(), vols = db.volumes()
            if let s = Hardware.connected(fresh: true).first(where: { db.match($0, disks: disks, volumes: vols) == id }) {
                updateJob(id) { $0.detail = "Done. Reading the drive…" }
                do { _ = try recordReading(s, after: c.type) }
                catch { jobsLock.lock(); lastError = "\(name) of \(disks[id]?.label ?? id) is saved, but the drive could not be read afterwards (\(error.localizedDescription)): press Read"; jobsLock.unlock() }
            }
        }
        git.commitData("\(name) \(db.disks()[id]?.label ?? id): \(c.summary)")
        setJob(id, nil)
    }

    func startFsck(_ id: String, volume: String) throws {
        let s = try connectedDevice(id)
        guard let v = s.volumes.first(where: { $0.uuid == volume }) else { throw AppError("That volume is not mounted.") }
        let started = isoNow()
        setJob(id, JobView(diskId: id, type: "fsck", startedAt: started, detail: "Checking \(v.name)…", volumeUuid: v.uuid))
        DispatchQueue.global(qos: .utility).async {
            let r = try? runCommand("/usr/sbin/diskutil", ["verifyVolume", v.device])
            let out = r?.output ?? "diskutil could not be run"
            let ok = r?.status == 0 || out.contains("appears to be OK")
            let problems = !ok && ["needs to be repaired", "corrupt", "invalid", "incorrect", "error"].contains { out.localizedCaseInsensitiveContains($0) }
            let status = ok ? "ok" : problems ? "problems" : "failed"
            let last = out.split(separator: "\n").last.map(String.init) ?? ""
            let finished = isoNow()
            // diskutil unmounts the volume for the check and mounts it again at the end: the page must see it back
            // when the job ends, or it would show the drive as not connected, without buttons.
            Hardware.waitForVolume(v.uuid, timeout: 15)
            self.finish(id, Check(type: "fsck", startedAt: started, finishedAt: finished, status: status,
                                  summary: ok ? "\(v.name): OK" : "\(v.name): \(last)", device: v.device,
                                  volumeUuid: v.uuid, volumeName: v.name, output: String(out.suffix(6000))))
        }
    }

    func startSpeed(_ id: String) throws {
        let s = try connectedDevice(id)
        let started = isoNow()
        setJob(id, JobView(diskId: id, type: "speed", startedAt: started, detail: "Waiting for your password…"))
        DispatchQueue.global(qos: .utility).async {
            var check = Check(type: "speed", startedAt: started, finishedAt: "", status: "failed", summary: "", device: s.device)
            do {
                let fd = try RawTest.open(device: s.device)
                defer { close(fd) }
                self.setJob(id, JobView(diskId: id, type: "speed", startedAt: isoNow(),
                                        detail: "Reading at 5 places on the disk, then 300 random reads", progress: 0))
                let r = RawTest.speed(fd: fd) { p in self.updateJob(id) { $0.progress = p } }
                check.status = "ok"; check.speed = r
                let mbps = r.zones.map(\.mbps)
                check.summary = String(format: "%.0f–%.0f MB/s, random %.1f ms", mbps.min() ?? 0, mbps.max() ?? 0, r.randomMsAvg)
            } catch {
                if error.localizedDescription == "Cancelled." { self.setJob(id, nil); return }   // password dialog cancelled
                check.summary = error.localizedDescription
            }
            check.finishedAt = isoNow()
            self.finish(id, check)
        }
    }

    /// Change a running job in place (progress). The page polls while jobs run.
    private func updateJob(_ id: String, _ change: (inout JobView) -> Void) {
        jobsLock.lock()
        if var j = jobs[id] { change(&j); jobs[id] = j }
        jobsLock.unlock()
    }

    private var stopRequested: Set<String> = []

    func surface(_ id: String, action: String) throws {
        if action == "pause" {
            jobsLock.lock(); stopRequested.insert(id); jobsLock.unlock()
            return
        }
        let s = try connectedDevice(id)
        var st = SurfaceState(device: s.device, sizeBytes: 0, bytesDone: 0, seconds: 0, unreadable: [], slow: [],
                              zones: Array(repeating: nil, count: 100), status: "running", updatedAt: isoNow())
        if action == "resume" {
            guard let prev = surfaceState(id) else { throw AppError("Nothing to resume.") }
            st = prev
        }
        jobsLock.lock(); stopRequested.remove(id); jobsLock.unlock()
        setJob(id, JobView(diskId: id, type: "surface", startedAt: st.startedAt ?? isoNow(), detail: "Waiting for your password…", surface: st))
        DispatchQueue.global(qos: .utility).async {
            let fd: Int32
            do { fd = try RawTest.open(device: s.device) }
            catch {
                self.setJob(id, nil)
                if error.localizedDescription != "Cancelled." {
                    self.jobsLock.lock(); self.lastError = error.localizedDescription; self.jobsLock.unlock()
                }
                return
            }
            defer { close(fd) }
            let path = self.surfacePath(id)
            RawTest.surface(fd: fd, device: s.device, state: &st,
                            shouldStop: { self.jobsLock.lock(); defer { self.jobsLock.unlock() }; return self.stopRequested.contains(id) },
                            save: { cur in
                                RawTest.write(cur, path)
                                self.updateJob(id) { $0.surface = cur; $0.detail = String(format: "%.1f %% · %.0f MB/s", cur.percent, cur.mbps) }
                            })
            self.jobsLock.lock(); self.stopRequested.remove(id); self.jobsLock.unlock()
            self.recordSurface(id, st)
        }
    }

    /// Record a stopped or finished surface read; keep its state for resuming unless it is over.
    private func recordSurface(_ id: String, _ st0: SurfaceState) {
        var st = st0
        var cause: [String] = []
        if st.status == "interrupted" {
            cause = SystemLog.recent()
            if cause.contains(where: { $0.localizedCaseInsensitiveContains("I/O error") }) {
                st.message = "The drive stopped responding after a read error and was disconnected."
            }
        }
        let found = st.unreadable.isEmpty ? "no unreadable areas" : "\(st.unreadable.count) unreadable MiB"
        var c = Check(type: "surface", startedAt: st.startedAt ?? st.updatedAt, finishedAt: isoNow(),
                      status: st.status == "interrupted" ? "paused" : st.status, summary: "", device: st.device, surface: st)
        c.summary = st.status == "complete" ? "Complete: \(found), \(st.slow.count) slow spots, \(Int(st.mbps)) MB/s"
            : String(format: "%@ at %.1f %% (%.0f GB): %@", st.status == "failed" ? "Stopped" : "Paused", st.percent,
                     Double(st.bytesDone) / 1e9, st.message ?? found)
        if !cause.isEmpty { c.output = cause.joined(separator: "\n") }
        finish(id, c)
        if ["complete", "failed"].contains(st.status) {
            try? FileManager.default.removeItem(atPath: surfacePath(id))
        } else {
            st.recorded = true; st.status = "paused"
            RawTest.write(st, surfacePath(id))
        }
    }

    /// Pause running surface reads (app quitting); returns once they have saved, at most a few seconds.
    func stopAll() {
        jobsLock.lock()
        let running = jobs.values.filter { ["surface", "checksum", "movecheck"].contains($0.type) }.map(\.diskId)
        stopRequested.formUnion(running)
        jobsLock.unlock()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            jobsLock.lock(); let busy = jobs.values.contains { ["surface", "checksum", "movecheck"].contains($0.type) }; jobsLock.unlock()
            if !busy { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    var lastError: String?

    // MARK: Checks of a move (Moves.swift)

    let movesLock = NSLock()
    var pathIndex: [String: (stamp: Date?, files: [String: FileEntry])] = [:]     // under movesLock
    private var checkingMoves: [String: String] = [:]                            // disk id → move, under jobsLock

    func beginMoveCheck(_ id: String, _ v: VolumeRecord) throws -> (root: String, device: String) {
        let s = try connectedDevice(v.diskId)
        guard let mv = s.volumes.first(where: { $0.uuid == v.uuid }) else { throw AppError("That volume is not mounted.") }
        jobsLock.lock(); stopRequested.remove(v.diskId); checkingMoves[v.diskId] = id; jobsLock.unlock()
        setJob(v.diskId, JobView(diskId: v.diskId, type: "movecheck", startedAt: isoNow(), detail: "Reading \(volumeLabel(v.uuid))…", volumeUuid: v.uuid, progress: 0))
        return (mv.mount, mv.device)
    }
    func movesBusy(_ id: String) -> Bool { jobsLock.lock(); defer { jobsLock.unlock() }; return checkingMoves.values.contains(id) }
    func moveCheckStopped(_ disk: String) -> Bool { jobsLock.lock(); defer { jobsLock.unlock() }; return stopRequested.contains(disk) }
    func moveCheckProgress(_ disk: String, _ p: Double, _ detail: String) { updateJob(disk) { $0.progress = p; $0.detail = detail } }
    func stopMoveCheck(_ volume: String) {
        guard let d = db.volumes()[volume]?.diskId else { return }
        jobsLock.lock(); if checkingMoves[d] != nil { stopRequested.insert(d) }; jobsLock.unlock()
    }
    func endMoveCheck(_ disk: String, _ problem: String?) {
        jobsLock.lock(); stopRequested.remove(disk); checkingMoves[disk] = nil; if let problem { lastError = problem }; jobsLock.unlock()
        setJob(disk, nil)
    }

    // MARK: Checksums

    private func checksumPath(_ uuid: String) -> String { jobsDir.appendingPathComponent("\(uuid)-checksum.json").path }
    private func checksumState(_ uuid: String) -> ChecksumState? {
        (try? Data(contentsOf: URL(fileURLWithPath: checksumPath(uuid)))).flatMap { try? JSON.decoder.decode(ChecksumState.self, from: $0) }
    }

    /// Start, resume or pause the checksum run of one volume (reads every file of its last file list).
    func checksum(_ uuid: String, action: String) throws {
        guard let v = db.volumes()[uuid] else { throw AppError("Unknown volume.") }
        if action == "pause" {
            jobsLock.lock(); stopRequested.insert(v.diskId); jobsLock.unlock()
            return
        }
        let snap = try connectedDevice(v.diskId)
        guard let mv = snap.volumes.first(where: { $0.uuid == uuid }) else { throw AppError("That volume is not mounted.") }
        guard let files = try? tree(uuid).files else { throw AppError("Scan the volume first (Volume content): checksums cover the files of its last scan.") }
        var st: ChecksumState
        if action == "resume", let prev = checksumState(uuid), prev.filesTotal == files.count {
            st = prev
            st.device = mv.device                            // the device name can change after reconnecting
        } else {
            st = ChecksumState(volume: uuid, volumeName: volumeLabel(uuid), device: mv.device, startedAt: isoNow(), updatedAt: isoNow(),
                               status: "running", index: 0, filesTotal: files.count, bytesTotal: files.reduce(0) { $0 + $1.size })
        }
        jobsLock.lock(); stopRequested.remove(v.diskId); jobsLock.unlock()
        setJob(v.diskId, JobView(diskId: v.diskId, type: "checksum", startedAt: st.startedAt, detail: "Reading \(st.volumeName)…",
                                 volumeUuid: uuid, progress: st.bytesTotal > 0 ? Double(st.bytesDone) / Double(st.bytesTotal) : 0, checksum: st))
        DispatchQueue.global(qos: .utility).async {
            var entries = self.db.checksums(uuid)
            let path = self.checksumPath(uuid)
            Checksummer.run(mount: mv.mount, files: files, entries: &entries, state: &st,
                            shouldStop: { self.jobsLock.lock(); defer { self.jobsLock.unlock() }; return self.stopRequested.contains(v.diskId) },
                            progress: { cur in
                                self.updateJob(v.diskId) { j in
                                    j.checksum = cur
                                    j.progress = cur.bytesTotal > 0 ? Double(cur.bytesDone) / Double(cur.bytesTotal) : 0
                                    j.detail = "\(cur.filesDone) of \(cur.filesTotal) files"
                                }
                            },
                            save: { cur, ents in
                                try? self.db.saveChecksums(uuid, ents)
                                RawTest.write(cur, path)
                            })
            self.jobsLock.lock(); self.stopRequested.remove(v.diskId); self.jobsLock.unlock()
            self.recordChecksum(uuid, st)
        }
    }

    /// Record a finished or paused checksum run as a check of the volume's disk; keep the state to resume.
    private func recordChecksum(_ uuid: String, _ st0: ChecksumState) {
        var st = st0
        guard let v = db.volumes()[uuid] else { return }
        var cause: [String] = []
        if st.status == "interrupted" {
            cause = SystemLog.recent()
            if cause.contains(where: { $0.localizedCaseInsensitiveContains("I/O error") }) {
                st.message = "The drive stopped responding after a read error and was disconnected."
            }
        }
        let problems = st.mismatchCount + st.unreadableCount > 0
        let status = st.status == "complete" ? (problems ? "problems" : "ok") : st.status == "failed" ? "failed" : "paused"
        var c = Check(type: "checksum", startedAt: st.startedAt, finishedAt: isoNow(), status: status,
                      summary: Checksummer.summary(st) + (st.status == "interrupted" ? " (\(st.message ?? "interrupted"))" : ""),
                      device: st.device, volumeUuid: uuid, volumeName: st.volumeName, output: cause.isEmpty ? nil : cause.joined(separator: "\n"), speed: nil, surface: nil)
        c.checksum = st
        finish(v.diskId, c)
        if st.status == "complete" { try? FileManager.default.removeItem(atPath: checksumPath(uuid)) }
        else { st.recorded = true; st.status = "paused"; RawTest.write(st, checksumPath(uuid)) }
    }

    var jobsDir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BackupManager/jobs")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private func surfacePath(_ id: String) -> String { jobsDir.appendingPathComponent("\(id)-surface.json").path }

    private func surfaceState(_ id: String) -> SurfaceState? {
        (try? Data(contentsOf: URL(fileURLWithPath: surfacePath(id)))).flatMap { try? JSON.decoder.decode(SurfaceState.self, from: $0) }
    }

    // MARK: Content

    struct VolumeContentView: Encodable {
        var volume: VolumeRecord
        var diskLabel: String
        var mount: String?               // when connected now
        var lastScan: ScanRecord?
        var scanCount: Int
        var space: SpaceCheck?           // used against listed, at the last complete scan
        var damaged: [String]?           // files that could not be read at the last complete scan (at most 200)
        var damagedCount: Int?
    }

    func contentView() -> [VolumeContentView] {
        let disks = db.disks()
        let mounted = Dictionary(Hardware.connected().flatMap(\.volumes).map { ($0.uuid, $0.mount) }, uniquingKeysWith: { a, _ in a })
        return db.volumes().values.map { v in
            let scans = db.scans(v.uuid), complete = scans.last { $0.status == "complete" }
            // Older scans did not record the space used: the drive's last reading has it (not for one of several volumes, which can share space).
            let reading = db.activeVolumes().values.filter { $0.diskId == v.diskId }.count > 1 ? nil
                : db.readings(v.diskId).last { $0.volumes.contains { $0.uuid == v.uuid } }?.volumes.first { $0.uuid == v.uuid }?.usedBytes
            return VolumeContentView(volume: v, diskLabel: disks[v.diskId]?.label ?? v.diskId, mount: mounted[v.uuid],
                                     lastScan: scans.last, scanCount: scans.count,
                                     space: Space.check(complete, used: reading, places: db.libraries(v.uuid, scan: complete)?.unlisted),
                                     damaged: complete?.damaged, damagedCount: complete?.damagedCount)
        }.sorted { ($0.diskLabel, $0.volume.name) < ($1.diskLabel, $1.volume.name) }
    }

    var changes: [String: ChangeCheck]?                         // ChangeLog.swift, under changesLock
    var changesAt: [String: (at: Date, list: Date?)] = [:]
    let changesLock = NSLock()

    private var trees: [String: (stamp: Date?, tree: FolderTree)] = [:]
    private let treeLock = NSLock()
    func tree(_ uuid: String) throws -> FolderTree {
        let stamp = db.fileListStamp(uuid)
        treeLock.lock(); defer { treeLock.unlock() }
        if let c = trees[uuid], c.stamp == stamp { return c.tree }
        guard let files = db.fileList(uuid) else { throw AppError("This volume has not been scanned yet.") }
        let t = FolderTree(files)
        trees[uuid] = (stamp, t)
        return t
    }

    struct FolderRow: Encodable { var name: String; var files: Int; var bytes: Int64; var newest: Int64; var kinds: [String: Int64] }
    struct FileRow: Encodable { var name: String; var path: String; var size: Int64; var mtime: Int64; var kind: String; var volume: String? = nil; var disk: String? = nil }
    struct FolderView: Encodable {
        var path: String
        var folder: FolderRow
        var subfolders: [FolderRow]
        var files: [FileRow]
        var filesShown: Int
        var filesDirect: Int
    }

    func folderView(_ uuid: String, path: String) throws -> FolderView {
        let t = try tree(uuid)
        guard let f = t.folders[path] else { throw AppError("Folder not found: \(path)") }
        let first = db.settings().showFirst
        let row = { (name: String, n: FolderTree.Folder) in FolderRow(name: name, files: n.files, bytes: n.bytes, newest: n.newest, kinds: n.kinds) }
        let subs = f.subfolders.compactMap { name -> FolderRow? in
            t.folders[path.isEmpty ? name : path + "/" + name].map { row(name, $0) }
        }.sorted { a, b in
            let ia = path.isEmpty ? first.firstIndex(of: a.name) : nil, ib = path.isEmpty ? first.firstIndex(of: b.name) : nil
            if ia != nil || ib != nil { return (ia ?? Int.max) < (ib ?? Int.max) }
            return a.bytes > b.bytes
        }
        let direct = f.direct.map { t.files[$0] }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        let shown = direct.prefix(2000).map { FileRow(name: String($0.path.split(separator: "/").last ?? ""), path: $0.path, size: $0.size, mtime: $0.mtime, kind: Kind.of($0.path)) }
        return FolderView(path: path, folder: row(path, f), subfolders: subs, files: Array(shown), filesShown: shown.count, filesDirect: direct.count)
    }

    func largest(_ uuid: String) throws -> [FileRow] {
        try tree(uuid).files.sorted { $0.size > $1.size }.prefix(100)
            .map { FileRow(name: String($0.path.split(separator: "/").last ?? ""), path: $0.path, size: $0.size, mtime: $0.mtime, kind: Kind.of($0.path)) }
    }

    /// Files and folders whose path contains every word of `q` (case-insensitive), across all scanned volumes.
    func search(_ q: String) -> (results: [FileRow], total: Int) {
        let words = q.lowercased().split(separator: " ").map(String.init).filter { !$0.isEmpty }
        guard !words.isEmpty else { return ([], 0) }
        var out: [FileRow] = [], total = 0
        for v in db.activeVolumes().values {
            guard let t = try? tree(v.uuid) else { continue }
            for f in t.files {
                let p = f.path.lowercased()
                guard words.allSatisfy({ p.contains($0) }) else { continue }
                total += 1
                if out.count < 500 {
                    out.append(FileRow(name: String(f.path.split(separator: "/").last ?? ""), path: f.path, size: f.size, mtime: f.mtime,
                                       kind: Kind.of(f.path), volume: v.uuid, disk: volumeLabel(v.uuid)))
                }
            }
        }
        return (out, total)
    }

    /// What a scan lists: a connected volume, or a Mac folder on this Mac and account.
    private struct ScanTarget { var root: String; var device: String; var name: String; var owner: String }
    private func scanTarget(_ id: String) throws -> ScanTarget {
        if let f = db.folders()[id] {
            guard db.isHere(f) else { throw AppError("\(f.name) is on \(db.onThisMac(f) ? "this Mac, in the account \(f.user)" : "another Mac (\(f.machine))"); scan it from there.") }
            return ScanTarget(root: f.path, device: "mac", name: f.name, owner: f.id)
        }
        guard let v = db.volumes()[id] else { throw AppError("Unknown volume.") }
        guard let snap = Hardware.connected().first(where: { $0.volumes.contains { $0.uuid == id } }),
              let mv = snap.volumes.first(where: { $0.uuid == id }) else { throw AppError("Connect the drive first.") }
        return ScanTarget(root: mv.mount, device: mv.device, name: mv.name, owner: v.diskId)
    }

    func startScan(_ uuid: String) throws {
        let t = try scanTarget(uuid)
        let mv = (mount: t.root, device: t.device, name: t.name)
        let key = "scan:" + uuid
        jobsLock.lock(); let busy = jobs[key] != nil; stopRequested.remove(key); jobsLock.unlock()
        if busy { throw AppError("A scan of this volume is already running.") }
        let started = Date()
        setJob(key, JobView(diskId: t.owner, type: "scan", startedAt: isoNow(), detail: "Listing files…", volumeUuid: uuid))
        DispatchQueue.global(qos: .utility).async {
            // Before listing: what changes during the scan comes after this place.
            let point = t.device == "mac" ? nil : ChangeLog.point(mv.mount)
            let r = Scanner.scan(mount: mv.mount,
                                 shouldStop: { self.jobsLock.lock(); defer { self.jobsLock.unlock() }; return self.stopRequested.contains(key) },
                                 progress: { n, bytes, folder in self.updateJob(key) { $0.detail = "\(n) files · \(bytes) bytes · \(folder)"; $0.scanFiles = n } })
            var kinds: [String: Tally] = [:]
            var bytes: Int64 = 0
            for f in r.files { kinds[Kind.of(f.path), default: Tally()].add(f.size); bytes += f.size }
            var rec = ScanRecord(scannedAt: isoNow(), durationS: (Date().timeIntervalSince(started) * 10).rounded() / 10,
                                 status: r.stopped ? "stopped" : "complete", device: mv.device, mount: mv.mount, volumeName: mv.name,
                                 files: r.files.count, bytes: bytes, folders: r.folders, byKind: kinds, skipped: r.skipped, errors: r.errors)
            if r.stopped {
                rec.message = "Stopped by you; the previous file list is kept."
            } else {
                if let old = self.db.fileList(uuid) {
                    let c = compareLists(old, r.files)
                    rec.added = c.added; rec.removed = c.removed; rec.modified = c.modified
                }
                if !r.damaged.isEmpty { rec.damaged = Array(r.damaged.prefix(200)); rec.damagedCount = r.damaged.count }
                do { try self.db.saveFileList(uuid, r.files) }
                catch { rec.status = "failed"; rec.message = "Could not save the file list: \(error.localizedDescription)" }
                if t.device != "mac" { rec.usedBytes = Space.used(mv.mount); rec.logPoint = point }
            }
            // What the scan did not list: libraries' other files, and where the space is when much more is used than listed.
            // The scan is saved first: this can take minutes.
            let gap = rec.usedBytes.map { Space.large($0 - bytes, used: $0) } ?? false
            let measure = rec.status == "complete" && t.device != "mac"
            var problems: [String] = []
            do { try self.db.addScan(uuid, rec) }
            catch { problems.append("the scan of \(self.volumeLabel(uuid)) could not be added to its history (\(error.localizedDescription)): its summary still shows the previous scan") }
            var msg = "Scan \(self.volumeLabel(uuid)): \(rec.files) files"
            if let a = rec.added, let rm = rec.removed, let m = rec.modified { msg += ", +\(a.files) −\(rm.files) ~\(m.files)" }
            if rec.status != "complete" { msg += " (\(rec.status))" }
            if let n = rec.damagedCount { msg += "; \(n) damaged" }
            // A drive's used and free space come from its readings: read it too, so its summary matches what was just
            // listed (Mac folders have no reading of their own).
            if rec.status != "failed", t.device != "mac" {
                if let snap = Hardware.connected(fresh: true).first(where: { $0.volumes.contains { $0.uuid == uuid } }) {
                    do { _ = try self.recordReading(snap); msg += "; read the drive" }
                    catch { problems.append("\(self.volumeLabel(uuid)) was scanned but could not be read afterwards (\(error.localizedDescription)): press Read to update its space") }
                } else { problems.append("\(self.volumeLabel(uuid)) was disconnected before it could be read after its scan: press Read when it is connected") }
            }
            func tell() { if !problems.isEmpty { self.jobsLock.lock(); self.lastError = problems.joined(separator: "; "); self.jobsLock.unlock() }; problems = [] }
            tell()
            if measure && (gap || !r.libraries.isEmpty) {
                self.git.commitData(msg)
                self.updateJob(key) { $0.measuring = 0; $0.detail = "The scan is saved. Measuring libraries…" }
                DispatchQueue.main.async { self.onChange?() }
                do {
                    if let m = try self.measureUnlisted(mv.mount, r.libraries, r.unwalked, gap: gap, key: key) {
                        try self.db.addLibraries(uuid, LibraryRecord(scannedAt: rec.scannedAt, at: isoNow(), libraries: m.libraries, unlisted: m.unlisted))
                        self.git.commitData("Measured the libraries of \(self.volumeLabel(uuid))")
                    }
                } catch { problems.append("\(self.volumeLabel(uuid)) was scanned, but its libraries were not measured: \(error.localizedDescription)") }
                tell()
            } else {
                if measure {
                    do { try self.db.addLibraries(uuid, LibraryRecord(scannedAt: rec.scannedAt, at: isoNow(), libraries: [], unlisted: nil)) }
                    catch { problems.append("could not record that \(self.volumeLabel(uuid)) has no libraries (\(error.localizedDescription))"); tell() }
                }
                self.git.commitData(msg)
            }
            self.jobsLock.lock(); self.stopRequested.remove(key); self.jobsLock.unlock()
            self.setJob(key, nil)
        }
    }

    /// The second part of a scan. Nil when stopped.
    private func measureUnlisted(_ mount: String, _ libraries: [String], _ unwalked: [String], gap: Bool, key: String) throws
        -> (libraries: [LibraryTotal], unlisted: [UnlistedPlace]?)? {
        let stop = { () -> Bool in self.jobsLock.lock(); defer { self.jobsLock.unlock() }; return self.stopRequested.contains(key) }
        guard let libs = Libraries.measure(mount, libraries, unwalked: unwalked, shouldStop: stop, progress: { n, name in
            self.updateJob(key) { $0.measuring = n; $0.detail = "The scan is saved. Measuring libraries: \(name)" }
        }) else { return nil }
        var places: [UnlistedPlace]?
        if gap {
            let rest = unwalked.filter { u in !libraries.contains { u == $0 || u.hasPrefix($0 + "/") } }
            guard let other = Space.measure(mount, rest, shouldStop: stop, progress: { n, name in
                self.updateJob(key) { $0.measuring = n; $0.detail = "The scan is saved. Measuring the space not listed: \(name)" }
            }) else { return nil }
            places = (other + libs.map { UnlistedPlace(kind: "library", name: $0.name, files: $0.files, bytes: $0.diskBytes, unreadable: $0.unreadable) })
                .filter { $0.bytes > 0 || $0.unreadable > 0 }.sorted { ($0.bytes, $1.name) > ($1.bytes, $0.name) }
        }
        // Unplugged meanwhile: what was counted is not the whole.
        guard diskPresent(mount: mount) else { throw AppError("the drive was disconnected.") }
        return (libs, places)
    }

    // MARK: Backups and super drive

    /// The drive's label; "label/volume" only when that drive holds more than one volume.
    func volumeLabel(_ uuid: String) -> String {
        if let f = db.folders()[uuid] { return "\(f.machine): \(f.name)" }
        let vols = db.volumes()
        guard let v = vols[uuid] else { return uuid }
        let disk = db.disks()[v.diskId]?.label ?? v.diskId
        if v.obsolete != nil { return "\(disk)/\(v.name) (obsolete)" }
        return vols.values.filter { $0.diskId == v.diskId && $0.obsolete == nil }.count > 1 ? "\(disk)/\(v.name)" : disk
    }

    private var comparisons: [String: Comparison] = [:]
    func comparison(_ primary: String, _ copy: String) -> Comparison? {
        let key = "\(primary)|\(copy)|\(db.fileListStamp(primary)?.timeIntervalSince1970 ?? 0)|\(db.fileListStamp(copy)?.timeIntervalSince1970 ?? 0)|\(db.scanStamp(primary))|\(db.scanStamp(copy))|\(db.checksumStamp(primary))|\(db.checksumStamp(copy))"
        treeLock.lock(); let cached = comparisons[key]; treeLock.unlock()
        if let cached { return cached }
        guard let p = try? tree(primary).files, let c = try? tree(copy).files else { return nil }
        var r = compareVolumes(p, c)
        let cp = db.checksums(primary), cc = db.checksums(copy)
        if !cp.isEmpty && !cc.isEmpty { verifyByChecksum(&r, p, c, cp, cc) }
        let ps = db.scans(primary).last { $0.status == "complete" }, cs = db.scans(copy).last { $0.status == "complete" }
        r.primaryScan = ps?.scannedAt
        r.copyScan = cs?.scannedAt
        // Inside libraries the lists have only the originals: the rest is compared by number of files and size.
        let pl = db.libraries(primary, scan: ps), cl = db.libraries(copy, scan: cs)
        if let pl, let cl { r.libraries = Libraries.compare(pl.libraries, cl.libraries) }
        else if pl.map({ !$0.libraries.isEmpty }) ?? ((ps?.skipped.libraryOther?.files ?? 0) > 0 || p.contains { FreeFileSync.library($0.path) != nil }) {
            r.librariesUnchecked = (pl == nil ? ["primary"] : []) + (cl == nil ? ["copy"] : [])
        }
        treeLock.lock(); comparisons[key] = r; treeLock.unlock()
        return r
    }

    struct VolumeRef: Encodable { var uuid: String; var label: String; var scanned: String?; var backup: String? }
    struct CopyView: Encodable { var volume: VolumeRef; var comparison: Comparison? }
    struct BackupView: Encodable { var backup: BackupRecord; var primary: VolumeRef; var copies: [CopyView] }
    struct BackupsView: Encodable { var backups: [BackupView]; var suggestions: [BackupSuggestion]; var volumes: [VolumeRef] }

    func backupsView() -> BackupsView {
        let all = db.backups(), vols = db.activeVolumes()
        var inBackup: [String: String] = [:]
        for b in all.values { inBackup[b.primary] = b.id; for c in b.copies { inBackup[c] = b.id } }
        func ref(_ u: String) -> VolumeRef {
            VolumeRef(uuid: u, label: volumeLabel(u), scanned: db.scans(u).last { $0.status == "complete" }?.scannedAt, backup: inBackup[u])
        }
        let views = all.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map { b in
            BackupView(backup: b, primary: ref(b.primary), copies: b.copies.map { c in
                var cmp = comparison(b.primary, c)
                cmp?.examples = [:]                                   // summary only; details on demand
                return CopyView(volume: ref(c), comparison: cmp)
            })
        }
        // Suggestions among volumes in no backup: by name (copy marker), else by shared content.
        let free = vols.values.filter { inBackup[$0.uuid] == nil }
        var sugg: [BackupSuggestion] = [], used = Set<String>()
        for a in free {
            let ba = Pairing.base(a.name)
            guard !ba.isCopy else { continue }
            for b in free where b.uuid != a.uuid && !used.contains(b.uuid) {
                let bb = Pairing.base(b.name)
                if bb.isCopy && bb.base == ba.base && !ba.base.isEmpty {
                    sugg.append(BackupSuggestion(primary: a.uuid, copy: b.uuid, reason: "names: \(b.name) looks like the copy of \(a.name)"))
                    used.insert(b.uuid)
                }
            }
        }
        let scannedFree = free.filter { !used.contains($0.uuid) && db.fileListStamp($0.uuid) != nil }
        for (i, a) in scannedFree.enumerated() {
            for b in scannedFree.dropFirst(i + 1) where !used.contains(a.uuid) && !used.contains(b.uuid) {
                guard let fa = try? tree(a.uuid).files, let fb = try? tree(b.uuid).files else { continue }
                let o = Pairing.overlap(fa, fb)
                if o >= 0.5 {
                    let (p, c) = fa.count >= fb.count ? (a, b) : (b, a)
                    sugg.append(BackupSuggestion(primary: p.uuid, copy: c.uuid, reason: "content: \(Int(o * 100)) % of the files match"))
                    used.insert(a.uuid); used.insert(b.uuid)
                }
            }
        }
        let refs = vols.keys.map(ref).sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        return BackupsView(backups: views, suggestions: sugg, volumes: refs)
    }

    private var superCache: (key: String, tree: SuperTree)?
    /// The folders the rules make (before the moves), and the dates taken that PhotoCatalog knows.
    private var madeCache: (key: String, folders: Set<String>)?
    private var takenCache: (key: String, dates: TakenDates)?

    private func superVolumes() -> [String] {
        (Array(db.activeVolumes().keys) + Array(db.folders().keys)).filter { db.fileListStamp($0) != nil }.sorted()
    }
    /// Every scanned volume's files. A Mac folder joins under its own name (its top-level files then have the folder as
    /// parent, as on a drive).
    private func superLists(_ vols: [String]) throws -> [(files: [FileEntry], macRoot: String?)] {
        let folders = db.folders()
        return try vols.map { id in
            let files = try tree(id).files
            guard let f = folders[id] else { return (files, nil) }
            return (files.map { FileEntry(path: f.name + "/" + $0.path, size: $0.size, mtime: $0.mtime) }, f.path)
        }
    }
    private func takenDates() -> TakenDates {
        let key = TakenDates.stamp(beside: db.root)
        treeLock.lock(); let c = takenCache; treeLock.unlock()
        if let c, c.key == key { return c.dates }
        let d = TakenDates(beside: db.root)
        treeLock.lock(); takenCache = (key, d); treeLock.unlock()
        return d
    }

    /// What other rules would change: files in another folder than now, and the files per top folder and type folder.
    struct LayoutPreview: Encodable {
        struct Row: Encodable { var folder: String; var before: Int; var after: Int }
        struct Example: Encodable { var file: String; var before: String; var after: String }
        var files: Int; var changed: Int; var rows: [Row]; var examples: [Example]
    }
    func layoutPreview(_ rules: [LayoutRule]) throws -> LayoutPreview {
        let l = db.layout(), mover = Mover(l.moves ?? []), lists = try superLists(superVolumes()), taken = takenDates()
        let a = Sorter(l.activeRules).sort(lists, taken: taken), b = Sorter(rules).sort(lists, taken: taken)
        var seen = Set<Int>(), changed = 0, before: [Substring: Int] = [:], after: [Substring: Int] = [:], examples: [LayoutPreview.Example] = []
        func top(_ p: String) -> Substring { p.split(separator: "/", maxSplits: 2).count < 2 ? p[...] : p[..<(p.split(separator: "/", maxSplits: 2)[1].endIndex)] }
        for (v, list) in lists.enumerated() {
            for (i, f) in list.files.enumerated() where seen.insert(f.path.hashValue).inserted {       // the same path on a copy: once
                before[top(a[v][i]), default: 0] += 1; after[top(b[v][i]), default: 0] += 1
                guard a[v][i] != b[v][i] else { continue }
                changed += 1
                if changed % 97 == 1, examples.count < 12 { examples.append(.init(file: f.path, before: mover.map(a[v][i]), after: mover.map(b[v][i]))) }
            }
        }
        let rows = Set(before.keys).union(after.keys).map { LayoutPreview.Row(folder: String($0), before: before[$0] ?? 0, after: after[$0] ?? 0) }
        return LayoutPreview(files: seen.count, changed: changed, rows: rows.sorted { $0.folder < $1.folder }, examples: examples)
    }
    func superTree() throws -> SuperTree {
        let vols = superVolumes()
        let key = vols.map { "\($0):\(db.fileListStamp($0)!.timeIntervalSince1970)" }.joined(separator: "|") + "|layout:\(db.layoutStamp())|taken:\(TakenDates.stamp(beside: db.root))"
        treeLock.lock(); let cached = superCache; treeLock.unlock()
        if let c = cached, c.key == key { return c.tree }
        guard !vols.isEmpty else { throw AppError("No volume has been scanned yet.") }
        // Each file goes to its place in the structure (data/layout.json): rules, then moved folders.
        let layout = db.layout(), mover = Mover(layout.moves ?? []), lists = try superLists(vols)
        let places = Sorter(layout.activeRules).sort(lists, taken: takenDates())
        var made: Set<String> = [], shown: [String: String] = [:]
        let mapped = lists.enumerated().map { v, list -> (volume: String, files: [FileEntry], physical: [String?]) in
            var files: [FileEntry] = [], phys: [String?] = []
            files.reserveCapacity(list.files.count); phys.reserveCapacity(list.files.count)
            for (i, f) in list.files.enumerated() {
                let p = places[v][i], folder: String
                if let c = shown[p] { folder = c } else {
                    folder = mover.map(p); shown[p] = folder
                    var up = p
                    while !up.isEmpty, made.insert(up).inserted { up = up.lastIndex(of: "/").map { String(up[..<$0]) } ?? "" }
                }
                let name = f.path.lastIndex(of: "/").map { f.path[f.path.index(after: $0)...] } ?? f.path[...]
                files.append(FileEntry(path: folder.isEmpty ? String(name) : folder + "/" + name, size: f.size, mtime: f.mtime))
                phys.append(f.path)
            }
            return (vols[v], files, phys)
        }
        var diskOf = db.volumes().mapValues(\.diskId)
        for f in db.folders().values { diskOf[f.id] = Machine.diskKey(f.machine) }
        let t = SuperTree(mapped, diskOf: diskOf, extraFolders: layout.folders)
        treeLock.lock(); madeCache = (key, made); treeLock.unlock()
        treeLock.lock(); superCache = (key, t); treeLock.unlock()
        return t
    }

    struct VolCount: Encodable { var uuid: String; var label: String; var files: Int }
    struct SuperFolderRow: Encodable {
        var name: String; var files: Int; var bytes: Int64; var newest: Int64; var single: Int; var singleBytes: Int64; var volumes: Int
        var bucketFiles: [Int]; var bucketBytes: [Int64]      // files with 1, 2, 3+ copies
        var kind: String = "made"        // made (by the rules) | user (you made it) | moved (shown away from its place)
        var movedFrom: String? = nil
    }
    struct Holding: Encodable { var uuid: String; var label: String; var size: Int64; var mtime: Int64; var physical: String? }
    struct SuperFileRow: Encodable { var name: String; var path: String; var size: Int64; var mtime: Int64; var holders: [Holding]; var copies: Int; var elsewhere: [String] }
    struct CopyBucket: Encodable { var copies: String; var files: Int; var bytes: Int64 }
    struct SuperFolderView: Encodable {
        var path: String
        var folder: SuperFolderRow
        var volumes: [VolCount]
        var subfolders: [SuperFolderRow]
        var files: [SuperFileRow]
        var filesDirect: Int
        var distribution: [CopyBucket]?   // root only: files by number of copies
        var buckets: [CopyBucket]         // this folder: files by number of copies
        var filter: String                // "all", "1", "2", "3+"
    }

    private func superFileRow(_ t: SuperTree, _ i: Int, _ label: (String) -> String) -> SuperFileRow {
        let e = t.entries[i], main = e.holders.max { $0.size < $1.size }!
        return SuperFileRow(name: String(e.path.split(separator: "/").last ?? ""), path: e.path, size: main.size, mtime: main.mtime,
                            holders: e.holders.map { Holding(uuid: $0.volume, label: label($0.volume), size: $0.size, mtime: $0.mtime, physical: $0.physical) },
                            copies: t.copies[i], elsewhere: (t.elsewhere[i] ?? []).map { "\(label($0.volume)): \($0.path)" })
    }

    struct SuperSearchView: Encodable { var results: [SuperFileRow]; var total: Int; var bytes: Int64; var buckets: [CopyBucket] }

    /// Files of the super drive whose path contains every word of `q`, optionally only those with 1, 2 or 3+ copies.
    func superSearch(_ q: String, copies filter: String) throws -> SuperSearchView {
        let t = try superTree()
        let bucket: Int? = ["1": 0, "2": 1, "3+": 2][filter]
        let words = q.lowercased().split(separator: " ").map(String.init).filter { !$0.isEmpty }
        var labels: [String: String] = [:]
        func label(_ u: String) -> String { if let l = labels[u] { return l }; let l = volumeLabel(u); labels[u] = l; return l }
        var hits: [Int] = [], bytes: Int64 = 0
        var bf = [0, 0, 0], bb: [Int64] = [0, 0, 0]
        for (i, e) in t.entries.enumerated() {
            let p = (e.path + "\n" + (e.holders[0].physical ?? "")).lowercased()      // also by where it really is
            guard !words.isEmpty, words.allSatisfy({ p.contains($0) }) else { continue }
            let b = min(max(t.copies[i], 1), 3) - 1, size = e.holders.map(\.size).max() ?? 0
            bf[b] += 1; bb[b] += size
            guard bucket == nil || bucket == b else { continue }
            bytes += size
            hits.append(i)
        }
        hits.sort { t.entries[$0].path.utf8.lexicographicallyPrecedes(t.entries[$1].path.utf8) }
        return SuperSearchView(results: hits.prefix(500).map { superFileRow(t, $0, label) }, total: hits.count, bytes: bytes,
                               buckets: (0..<3).map { CopyBucket(copies: ["1", "2", "3+"][$0], files: bf[$0], bytes: bb[$0]) })
    }

    func superFolder(_ path: String, copies filter: String = "all") throws -> SuperFolderView {
        let bucket: Int? = ["1": 0, "2": 1, "3+": 2][filter]
        let t = try superTree()
        guard let f = t.folders[path] else { throw AppError("Folder not found: \(path)") }
        var labels: [String: String] = [:]
        func label(_ u: String) -> String { if let l = labels[u] { return l }; let l = volumeLabel(u); labels[u] = l; return l }
        func row(_ name: String, _ n: SuperTree.Folder) -> SuperFolderRow {
            // With a filter, a folder's files and size count only the matching files.
            SuperFolderRow(name: name, files: bucket.map { n.bucketFiles[$0] } ?? n.files, bytes: bucket.map { n.bucketBytes[$0] } ?? n.bytes,
                           newest: n.newest, single: n.single, singleBytes: n.singleBytes, volumes: n.volumes.count,
                           bucketFiles: n.bucketFiles, bucketBytes: n.bucketBytes)
        }
        let first = db.settings().showFirst
        let layout = db.layout(), userFolders = Set(layout.folders)
        func describe(_ r: inout SuperFolderRow, _ full: String) {
            if let m = layout.moves?.first(where: { $0.to == full }) { r.kind = "moved"; r.movedFrom = m.from }
            if userFolders.contains(full) { r.kind = "user" }
        }
        let subs = f.subfolders.compactMap { n -> SuperFolderRow? in
            let full = path.isEmpty ? n : path + "/" + n
            guard let node = t.folders[full] else { return nil }
            var r = row(n, node); describe(&r, full); return r
        }.filter { $0.files > 0 || $0.kind == "user" }.sorted { a, b in
            let ia = path.isEmpty ? first.firstIndex(of: a.name) : nil, ib = path.isEmpty ? first.firstIndex(of: b.name) : nil
            if ia != nil || ib != nil { return (ia ?? Int.max) < (ib ?? Int.max) }
            return a.bytes > b.bytes
        }
        let direct = f.direct.filter { i in bucket.map { min(max(t.copies[i], 1), 3) - 1 == $0 } ?? true }
            .sorted { t.entries[$0].path.localizedStandardCompare(t.entries[$1].path) == .orderedAscending }
        let files = direct.prefix(2000).map { superFileRow(t, $0, label) }
        var dist: [CopyBucket]?
        if path.isEmpty {
            var b: [String: (Int, Int64)] = [:]
            for (i, e) in t.entries.enumerated() {
                let k = t.copies[i] >= 3 ? "3+" : String(t.copies[i])
                let s = e.holders.map(\.size).max() ?? 0
                b[k, default: (0, 0)].0 += 1; b[k, default: (0, 0)].1 += s
            }
            dist = ["1", "2", "3+"].map { CopyBucket(copies: $0, files: b[$0]?.0 ?? 0, bytes: b[$0]?.1 ?? 0) }
        }
        var current = row(path, f); describe(&current, path)
        return SuperFolderView(path: path, folder: current,
                               volumes: f.volumes.map { VolCount(uuid: $0.key, label: label($0.key), files: $0.value) }.sorted { ($0.files, $1.label) > ($1.files, $0.label) },
                               subfolders: subs, files: files, filesDirect: direct.count, distribution: dist,
                               buckets: (0..<3).map { CopyBucket(copies: ["1", "2", "3+"][$0], files: f.bucketFiles[$0], bytes: f.bucketBytes[$0]) },
                               filter: bucket == nil ? "all" : filter)
    }

    // MARK: FreeFileSync jobs

    struct SyncJobsView: Encodable {
        var jobs: [SyncJob]
        var blocked: String?             // why the jobs cannot be opened now
        var from: String?, to: String?   // where the two volumes are mounted
        var freeBytes: Int64?            // free on the copy now, else at its last reading
        var freeIsLive: Bool
        var primaryFreeBytes: Int64?     // the same for the primary (for files copied back to it)
        var primaryFreeIsLive: Bool
    }

    private func syncLists(_ primary: String, _ copy: String) throws -> (files: [FileEntry], lists: SyncLists) {
        guard let b = db.backups()[primary], b.copies.contains(copy) else { throw AppError("Unknown backup.") }
        guard let p = try? tree(primary).files, let c = try? tree(copy).files else { throw AppError("Scan both volumes first.") }
        var lists = SyncLists()
        _ = compareVolumes(p, c) { lists = $0 }
        return (p, lists)
    }

    func syncJobs(_ primary: String, _ copy: String, fresh: Bool = false) throws -> SyncJobsView {
        let (files, lists) = try syncLists(primary, copy)
        // The volumes are found by their ID, never by name.
        let vols = Hardware.connected(fresh: fresh).flatMap(\.volumes)
        let p = vols.first { $0.uuid == primary }, c = vols.first { $0.uuid == copy }
        var blocked: String?
        if !FileManager.default.fileExists(atPath: FreeFileSync.app) { blocked = "FreeFileSync is not in Applications." }
        else if p == nil || c == nil {
            blocked = "Connect " + [p == nil ? volumeLabel(primary) : nil, c == nil ? volumeLabel(copy) : nil].compactMap { $0 }.joined(separator: " and ") + " to open the jobs."
        }
        func known(_ u: String) -> Int64? {
            db.volumes()[u].flatMap { db.readings($0.diskId).last { $0.volumes.contains { $0.uuid == u } } }?.volumes.first { $0.uuid == u }?.freeBytes
        }
        return SyncJobsView(jobs: FreeFileSync.jobs(primary: files, lists: lists), blocked: blocked, from: p?.mount, to: c?.mount,
                            freeBytes: c?.freeBytes ?? known(copy), freeIsLive: c != nil,
                            primaryFreeBytes: p?.freeBytes ?? known(primary), primaryFreeIsLive: p != nil)
    }

    /// Write one job for the drives as they are mounted now and open it. FreeFileSync starts nothing by itself.
    func openSyncJob(_ primary: String, _ copy: String, kind: String, reveal: Bool) throws -> String {
        let v = try syncJobs(primary, copy, fresh: true)
        if let b = v.blocked { throw AppError(b) }
        guard let job = v.jobs.first(where: { $0.kind == kind }), let from = v.from, let to = v.to else { throw AppError("That job is no longer needed.") }
        return try openJob(job, left: from, right: to, name: "\(volumeLabel(primary)) to \(volumeLabel(copy)) - \(job.title)", reveal: reveal)
    }

    /// Write a job for two folders and open it, or show it in Finder.
    @discardableResult
    func openJob(_ job: SyncJob, left from: String, right to: String, name: String, reveal: Bool) throws -> String {
        guard FileManager.default.fileExists(atPath: FreeFileSync.app) else { throw AppError("FreeFileSync is not in Applications.") }
        let dir = jobsDir.deletingLastPathComponent().appendingPathComponent("freefilesync")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = name.map { "/:".contains($0) ? "-" : $0 }
        let url = dir.appendingPathComponent(String(name) + ".ffs_gui")
        if ["update", "moved", "remove"].contains(job.kind) { TrashFolder.expect(to) }
        try Data(FreeFileSync.xml(job, left: from, right: to).utf8).write(to: url, options: .atomic)
        DispatchQueue.main.async {
            if reveal { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            else { NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: FreeFileSync.app), configuration: .init()) }
        }
        return url.path
    }

    // MARK: Mac folders

    private var indexCache: (key: String, index: DriveIndex)?
    /// Copy keys of every scanned drive volume → the drives holding them.
    func drivesIndex() -> DriveIndex {
        let vols = db.activeVolumes().values.filter { db.fileListStamp($0.uuid) != nil }.sorted { $0.uuid < $1.uuid }
        let folders = db.folders().keys.filter { db.fileListStamp($0) != nil }.sorted()
        let key = (vols.map(\.uuid) + folders).map { "\($0):\(db.fileListStamp($0)!.timeIntervalSince1970)" }.joined(separator: "|")
        treeLock.lock(); let cached = indexCache; treeLock.unlock()
        if let c = cached, c.key == key { return c.index }
        // The Mac folders' files, by name, size and date: only these are looked for in other folders on the drives.
        var wanted = Set<String>()
        for id in folders { for f in (try? tree(id).files) ?? [] { wanted.insert(DriveIndex.fileKey(f.path, f.size, f.mtime)) } }
        let idx = driveIndex(vols.compactMap { v in (try? tree(v.uuid).files).map { (v.diskId, $0) } }, wanted: wanted)
        treeLock.lock(); indexCache = (key, idx); treeLock.unlock()
        return idx
    }

    struct MacFolderView: Encodable {
        var folder: FolderRecord
        var onThisMac: Bool              // on this Mac (by its name), whichever account
        var here: Bool                   // scannable from this Mac and account
        var lastScan: ScanRecord?
        var scanCount: Int
        var status: FolderStatus?        // summary (no examples)
    }

    func foldersView() -> [MacFolderView] {
        let idx = drivesIndex(), disks = db.disks()
        let me = Machine.name
        return db.folders().values.sorted { ($0.machine != me ? 1 : 0, $0.machine, $0.path) < ($1.machine != me ? 1 : 0, $1.machine, $1.path) }.map { f in
            let scans = db.scans(f.id)
            var st = (try? tree(f.id).files).map { folderStatus(f, $0, index: idx, label: { disks[$0]?.label ?? $0 }) }
            st?.examples = []; st?.elsewhereExamples = []
            return MacFolderView(folder: f, onThisMac: db.onThisMac(f), here: db.isHere(f), lastScan: scans.last, scanCount: scans.count, status: st)
        }
    }

    /// Where a Mac folder's FreeFileSync job copies to until the user picks the drive in FreeFileSync: a folder
    /// with the Mac folder's name, so that once copied its files match by folder name.
    static func newDriveTarget(_ f: FolderRecord) -> String { "/Volumes/NEW DRIVE/" + f.name }

    /// Write a FreeFileSync job that copies the Mac folder's files with no copy on a drive (with `elsewhere`, also
    /// those a drive has only in another folder) to a new drive, and open it. FreeFileSync starts nothing by itself.
    func openFolderJob(_ id: String, elsewhere: Bool, reveal: Bool) throws -> String {
        guard let f = db.folders()[id] else { throw AppError("Unknown folder.") }
        guard db.isHere(f) else { throw AppError("\(f.name) is not on this Mac and account: open the job on its own Mac.") }
        guard FileManager.default.fileExists(atPath: FreeFileSync.app) else { throw AppError("FreeFileSync is not in Applications.") }
        guard let files = try? tree(f.id).files else { throw AppError("Scan the folder first.") }
        let gaps = folderGaps(f, files, index: drivesIndex())
        let todo = gaps.none + (elsewhere ? gaps.elsewhere : [])
        guard var job = FreeFileSync.jobs(primary: files, lists: SyncLists(missing: todo)).first else { throw AppError("Nothing to copy: every file has a copy on a drive.") }
        job.title = "Back up \(f.name)" + (elsewhere ? " (also files in a different folder)" : "")
        job.intent = "Files of the Mac folder \(f.name) with no copy on a drive\(elsewhere ? ", and those a drive has only in another folder" : ""). Choose the drive on the right (the job points to \(API.newDriveTarget(f)) until you do)."
        let dir = jobsDir.deletingLastPathComponent().appendingPathComponent("freefilesync")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = "\(f.machine) \(f.name) to a new drive\(elsewhere ? " (all)" : "")".map { "/:".contains($0) ? "-" : $0 }
        let url = dir.appendingPathComponent(String(name) + ".ffs_gui")
        try Data(FreeFileSync.xml(job, left: f.path, right: API.newDriveTarget(f)).utf8).write(to: url, options: .atomic)
        DispatchQueue.main.async {
            if reveal { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            else { NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: FreeFileSync.app), configuration: .init()) }
        }
        return url.path
    }

    /// Ask for folders with the macOS folder picker (runs on the main thread) and add them.
    func pickFolders() throws -> [String] {
        var urls: [URL] = []
        DispatchQueue.main.sync {
            let p = NSOpenPanel()
            p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = true
            p.message = "Choose folders on this Mac that should be backed up"
            p.prompt = "Add"
            if p.runModal() == .OK { urls = p.urls }
        }
        var added: [String] = []
        for u in urls { added.append(try db.addFolder(path: u.path).name) }
        return added
    }

    // MARK: Routing

    /// Returns a JSON string. Throws AppError for messages meant for the user.
    func handle(method: String, path: String, body: [String: Any]) throws -> String {
        let p = path.split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
        guard p.first == "api" else { throw AppError("Unknown request \(path)") }
        let r = Array(p.dropFirst())
        let ok = try JSON.string(["ok": true])
        switch (method, r.count, r.first, r.count > 2 ? r[2] : nil) {
        case ("GET", 1, "drives", _):
            return try JSON.string(drivesView())
        case ("POST", 1, "read", _):
            return try JSON.string(["read": try read(device: body["device"] as? String)])
        case ("POST", 3, "disks", "edit"):
            try db.edit(r[1], label: body["label"] as? String, location: body["location"] as? String,
                        purchaseDate: body["purchase_date"] as? String, notes: body["notes"] as? String)
            git.commitData("Edit drive \(db.disks()[r[1]]?.label ?? r[1])")
            return ok
        case ("POST", 3, "disks", "symptoms"):
            try db.addSymptom(r[1], date: body["date"] as? String ?? "", text: body["text"] as? String ?? "")
            git.commitData("Symptom noted on \(db.disks()[r[1]]?.label ?? r[1])")
            return ok
        case ("DELETE", 4, "disks", "symptoms"):
            try db.removeSymptom(r[1], index: Int(r[3]) ?? -1)
            git.commitData("Symptom removed on \(db.disks()[r[1]]?.label ?? r[1])")
            return ok
        case ("POST", 3, "disks", "fsck"):
            try startFsck(r[1], volume: body["volume"] as? String ?? "")
            return ok
        case ("POST", 3, "disks", "speed"):
            try startSpeed(r[1])
            return ok
        case ("POST", 3, "disks", "surface"):
            try surface(r[1], action: body["action"] as? String ?? "start")
            return ok
        case ("DELETE", 2, "disks", _):
            let name = db.disks()[r[1]]?.label ?? r[1]
            try db.forget(r[1])
            git.commitData("Forget drive \(name)")
            return ok
        case ("GET", 1, "content", _):
            return try JSON.string(contentView())
        case ("GET", 2, "search", _):
            let (res, total) = search(r[1])
            struct R: Encodable { var results: [FileRow]; var total: Int }
            return try JSON.string(R(results: res, total: total))
        case ("GET", _, "volumes", "folder"):
            return try JSON.string(folderView(r[1], path: r.dropFirst(3).joined(separator: "/")))
        case ("GET", 3, "volumes", "largest"):
            return try JSON.string(largest(r[1]))
        case ("GET", 3, "volumes", "scans"):
            return try JSON.string(db.scans(r[1]))
        case ("POST", 3, "volumes", "role"):
            let role = body["role"] as? String ?? "none", backup = body["backup"] as? String
            try db.setRole(r[1], role: role, backup: backup)
            let what = role == "primary" ? "primary" : role == "copy" ? "copy of \(db.backups()[backup ?? ""]?.name ?? "?")" : "not in a backup"
            git.commitData("\(volumeLabel(r[1])): \(what)")
            return ok
        case ("POST", 3, "volumes", "obsolete"):
            let on = body["obsolete"] as? Bool ?? true
            jobsLock.lock(); let busy = jobs.values.contains { $0.volumeUuid == r[1] }; jobsLock.unlock()
            if on && busy { throw AppError("A check or scan of this volume is running.") }
            try db.setObsolete(r[1], on)
            git.commitData("\(volumeLabel(r[1])): \(on ? "marked obsolete" : "no longer marked obsolete")")
            return ok
        case ("DELETE", 2, "volumes", _):
            jobsLock.lock(); let running = jobs.values.contains { $0.volumeUuid == r[1] }; jobsLock.unlock()
            if running { throw AppError("A check or scan of this volume is running.") }
            let name = volumeLabel(r[1])
            try db.removeVolume(r[1])
            try? FileManager.default.removeItem(atPath: checksumPath(r[1]))
            git.commitData("Remove \(name) from the record")
            return ok
        case ("POST", 3, "volumes", "checksum"):
            try checksum(r[1], action: body["action"] as? String ?? "start"); return ok
        case ("GET", 3, "volumes", "empty"):
            return try JSON.string(emptyFolders(r[1]))
        case ("POST", 3, "volumes", "empty"):
            guard let paths = body["paths"] as? [String] else { throw AppError("No folders.") }
            return try JSON.string(cleanEmptyFolders(r[1], paths))
        case ("POST", 3, "volumes", "reconnect"):
            try reconnect(r[1]); return ok
        case ("GET", 3, "volumes", "caches"):
            return try JSON.string(appCaches(r[1]))
        case ("POST", 3, "volumes", "caches"):
            guard let paths = body["paths"] as? [String] else { throw AppError("No caches.") }
            return try JSON.string(cleanCaches(r[1], paths))
        case ("POST", 3, "volumes", "scan"):
            try startScan(r[1]); return ok
        case ("POST", 3, "volumes", "stop"):
            jobsLock.lock(); stopRequested.insert("scan:" + r[1]); jobsLock.unlock(); return ok
        case ("GET", 1, "folders", _):
            return try JSON.string(foldersView())
        case ("POST", 2, "files", _) where r[1] == "recheck":
            guard let paths = body["paths"] as? [String] else { throw AppError("No paths.") }
            return try JSON.string(recheck(paths, by: body["by"] as? String ?? "Another app"))
        case ("POST", 2, "folders", _) where r[1] == "add":
            // `paths`: chosen in another app, else asked here
            let added = try (body["paths"] as? [String])?.map { try db.addFolder(path: $0).name } ?? pickFolders()
            if !added.isEmpty { git.commitData("Add Mac folder\(added.count > 1 ? "s" : "") \(added.joined(separator: ", ")) (\(Machine.name))") }
            return try JSON.string(["added": added])
        case ("GET", 3, "folders", "status"):
            guard let f = db.folders()[r[1]] else { throw AppError("Unknown folder.") }
            guard let files = try? tree(f.id).files else { throw AppError("Scan the folder first.") }
            let disks = db.disks()
            return try JSON.string(folderStatus(f, files, index: drivesIndex(), label: { disks[$0]?.label ?? $0 }))
        case ("POST", 3, "folders", "job"):
            let path = try openFolderJob(r[1], elsewhere: body["elsewhere"] as? Bool ?? false, reveal: body["reveal"] as? Bool ?? false)
            return try JSON.string(["file": path])
        case ("DELETE", 2, "folders", _):
            guard let f = db.folders()[r[1]] else { throw AppError("Unknown folder.") }
            try db.removeFolder(f.id)
            git.commitData("Remove Mac folder \(f.name) (\(f.machine)) from the list")
            return ok
        case ("GET", 1, "copies", _):
            return try JSON.string(copiesView(body["copies"] as? String ?? "1"))
        case ("GET", 1, "changes", _):
            return try JSON.string(changeChecks(fresh: body["fresh"] as? Bool ?? false))
        case (_, _, "moves", _):
            return try handleMoves(method, r, body)
        case ("GET", 1, "duplicates", _):
            return try JSON.string(duplicatesView(body["drive"] as? String))
        case ("POST", 2, "duplicates", _) where r[1] == "job":
            let picks = try (body["picks"] as? [[String: Any]] ?? []).map { p -> DuplicatesPick in
                guard let g = p["group"] as? String, let f = p["from"] as? [Int] else { throw AppError("No folder chosen.") }
                return DuplicatesPick(group: g, from: f)
            }
            struct Out: Encodable { var jobs: [String]; var files: Int; var left: Int }
            let j = try openDuplicatesJob(drive: body["drive"] as? String ?? "", picks: picks, reveal: body["reveal"] as? Bool ?? false)
            return try JSON.string(Out(jobs: j.jobs, files: j.files, left: j.left))
        case ("POST", 1, "finder", _):
            try showInFinder(body["volume"] as? String ?? "", body["path"] as? String ?? "")
            return ok
        case ("POST", 2, "copies", _) where r[1] == "job":
            return try JSON.string(["file": try openDeleteJob(body["list"] as? String ?? "", reveal: body["reveal"] as? Bool ?? false)])
        case ("GET", 1, "backups", _):
            return try JSON.string(backupsView())
        case ("GET", 4, "backups", "compare"):
            guard let c = comparison(r[1], r[3]) else { throw AppError("Scan both volumes first.") }
            return try JSON.string(c)
        case ("GET", 4, "backups", "jobs"):
            return try JSON.string(syncJobs(r[1], r[3]))
        case ("POST", 4, "backups", "jobs"):
            let path = try openSyncJob(r[1], r[3], kind: body["kind"] as? String ?? "", reveal: body["reveal"] as? Bool ?? false)
            return try JSON.string(["file": path])
        case ("POST", 1, "backups", _):
            try db.saveBackup(name: body["name"] as? String ?? "", primary: body["primary"] as? String ?? "",
                              copies: body["copies"] as? [String] ?? [], replacing: body["replacing"] as? String)
            git.commitData("Backup \(body["name"] as? String ?? ""): \(volumeLabel(body["primary"] as? String ?? "")) → \((body["copies"] as? [String] ?? []).map(volumeLabel).joined(separator: ", "))")
            return ok
        case ("POST", 3, "backups", "rename"):
            let old = db.backups()[r[1]]?.name ?? r[1]
            try db.renameBackup(r[1], to: body["name"] as? String ?? "")
            git.commitData("Rename backup \(old) → \(db.backups()[r[1]]?.name ?? "")")
            return ok
        case ("DELETE", 2, "backups", _):
            let name = db.backups()[r[1]]?.name ?? r[1]
            try db.deleteBackup(r[1])
            git.commitData("Remove backup \(name)")
            return ok
        case ("GET", 1, "layout", _):
            struct R: Encodable { var rules: [LayoutRule]; var standard: Bool; var types: [String]; var fields: [String]; var moves: [LayoutMove]; var folders: [String] }
            let l = db.layout()
            return try JSON.string(R(rules: l.activeRules, standard: l.rules == nil, types: Layout.types + ["any"], fields: Layout.fields.sorted(), moves: l.moves ?? [], folders: l.folders))
        case ("POST", 2, "layout", _) where r[1] == "preview":
            return try JSON.string(layoutPreview(try LayoutEdit.rules(body).map(Layout.checked) ?? Layout.standard))
        case ("POST", 1, "layout", _):
            _ = try superTree()                               // the folders the rules make now
            treeLock.lock(); let made = madeCache?.folders ?? []; treeLock.unlock()
            db.lock.lock(); defer { db.lock.unlock() }        // read, change and save as one step
            var l = db.layout()
            let what = try LayoutEdit.apply(&l, op: body["op"] as? String ?? "", body, made: made)
            try db.saveLayout(l)
            git.commitData("Super drive: \(what)")
            return ok
        case ("GET", 2, "super", _) where r[1] == "search":
            return try JSON.string(superSearch(body["q"] as? String ?? "", copies: body["copies"] as? String ?? "all"))
        case ("GET", _, "super", _) where r.count >= 2 && r[1] == "folder":
            return try JSON.string(superFolder(r.dropFirst(2).joined(separator: "/"), copies: body["copies"] as? String ?? "all"))
        case ("GET", 1, "info", _):
            // For the help page: version, this account's data folder, its branch and repository.
            let remote = (try? git.run("remote", "get-url", "origin"))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let branch = (try? git.run("rev-parse", "--abbrev-ref", "HEAD"))?.trimmingCharacters(in: .whitespacesAndNewlines)
            return try JSON.string(["version": Update.currentVersion, "data_folder": db.root.path, "branch": branch ?? "",
                                    "remote": remote ?? "", "app": Bundle.main.bundlePath, "machine": Machine.name, "user": Machine.user])
        case ("GET", 1, "update", _):
            return try JSON.string(Update.check())
        case ("POST", 2, "update", _) where r[1] == "install":
            let u = Update.check()
            guard u.newer else { throw AppError(u.error ?? "Already up to date.") }
            Update.relaunch(try Update.install(u))
            return ok
        case ("POST", 1, "open", _):
            // Open a GitHub page (release download) in the default browser.
            guard let s = body["url"] as? String, s.hasPrefix("https://github.com/"), let u = URL(string: s) else { throw AppError("Not a GitHub link.") }
            DispatchQueue.main.async { NSWorkspace.shared.open(u) }
            return ok
        case (_, 2, "assistant", _):
            return try Assistant.request(method, r[1], body)
        case ("GET", 1, "git", _):
            var s = git.status(); s.syncError = autoSync?.error
            return try JSON.string(s)
        case ("POST", 1, "sync", _):
            return try JSON.string(["message": try byHand(git.sync)])
        case ("POST", 1, "merge", _):
            return try JSON.string(["message": try byHand(git.mergeRemote)])
        case ("POST", 1, "restore", _):
            return try JSON.string(["message": try byHand(git.restoreFromRemote)])
        default:
            throw AppError("Unknown request \(method) \(path)")
        }
    }
}
