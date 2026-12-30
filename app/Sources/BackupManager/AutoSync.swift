import AppKit

/// Sync of the data folder (the Sync button and the automatic one, see docs/DESIGN.md, Automatic sync).
/// One sync at a time in a folder, also across accounts (its own lock). The data lock is held only while files change
/// (commit, rebase), never while waiting for the network: a slow connection must not block saving.

/// Raise it, and write data-format.json {"version": N} at the root of the data folder, when an older app could damage the data.
let dataFormat = 1

struct SyncConflict: LocalizedError {
    let detail: String
    var errorDescription: String? {
        "Sync stopped: this Mac and GitHub both changed the same data. Nothing was changed locally. Use Merge to combine both, or Use GitHub's Data to drop this Mac's unsynced changes.\n\n\(detail)"
    }
}
/// Changes from other Macs must wait (a task uses the data, or the user is editing).
struct SyncPostponed: Error {}

/// The git commands of one sync: no questions, a time limit, and a way to stop them that leaves no process behind.
final class SyncRun: @unchecked Sendable {
    private let end: Date
    private let lock = NSLock()
    private var stopped = false, pid: pid_t = 0
    private nonisolated(unsafe) static var running: SyncRun?
    private static let runningLock = NSLock()
    static var current: SyncRun? {
        get { runningLock.lock(); defer { runningLock.unlock() }; return running }
        set { runningLock.lock(); running = newValue; runningLock.unlock() }
    }

    private let stoppable: Bool
    init(limit: Double, stoppable: Bool = true) { end = Date().addingTimeInterval(limit); self.stoppable = stoppable }

    func stop() { guard stoppable else { return }; lock.lock(); stopped = true; lock.unlock() }
    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    /// At once, when the app can't wait any longer.
    func kill() { lock.lock(); stopped = true; if pid > 0 { Self.signal(pid, SIGKILL) }; lock.unlock() }

    /// git starts helpers (ssh, git-remote-https): the whole group gets the signal.
    private static func signal(_ pid: pid_t, _ s: Int32) { if getpgid(pid) == pid || getpgid(pid) < 0 { Darwin.kill(-pid, s) } else { Darwin.kill(pid, s) } }

    /// `reserve`: seconds of the time limit to leave for what comes after this command.
    @discardableResult
    func git(_ g: Git, _ args: [String], reserve: Double) throws -> String {
        let until = end.addingTimeInterval(-reserve)
        guard !isStopped, until > Date() else { throw AppError("no answer in time") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Git.exe)
        p.arguments = ["-c", "safe.directory=\(g.root.path)", "-c", "gc.auto=0", "-c", "maintenance.auto=false",
                       "-c", "http.lowSpeedLimit=1000", "-c", "http.lowSpeedTime=30"] + args
        p.currentDirectoryURL = g.root
        var env = ProcessInfo.processInfo.environment
        let ssh = env["GIT_SSH_COMMAND"] ?? (try? g.run("config", "core.sshCommand"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "ssh"
        env["GIT_SSH_COMMAND"] = ssh + " -o BatchMode=yes -o ConnectTimeout=15"
        env["GIT_TERMINAL_PROMPT"] = "0"; env["GIT_ASKPASS"] = ""; env["GCM_INTERACTIVE"] = "never"; env["LC_ALL"] = "C"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe; p.standardInput = FileHandle.nullDevice
        final class Box: @unchecked Sendable { var data = Data() }
        let box = Box(), exited = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }   // waitUntilExit on another thread can miss the end and wait for ever
        lock.lock()
        do { try p.run() } catch { lock.unlock(); throw error }
        let id = p.processIdentifier
        pid = id; lock.unlock()
        defer { lock.lock(); pid = 0; lock.unlock() }
        DispatchQueue.global(qos: .userInitiated).async {
            box.data = pipe.fileHandleForReading.readDataToEndOfFile()
            exited.wait()
            done.signal()
        }
        while done.wait(timeout: .now() + 0.05) == .timedOut {
            guard isStopped || Date() > until else { continue }
            Self.signal(id, SIGTERM)                     // git removes its lock files
            if done.wait(timeout: .now() + min(1, reserve / 2)) == .timedOut { Self.signal(id, SIGKILL); _ = done.wait(timeout: .now() + 0.2) }
            throw AppError("no answer in time")
        }
        let out = String(decoding: box.data, as: UTF8.self)
        guard p.terminationStatus == 0 else { throw AppError(out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return out
    }
}

extension Git {
    private var gitDir: URL {
        var dir: ObjCBool = false
        let own = root.appendingPathComponent(".git")
        if FileManager.default.fileExists(atPath: own.path, isDirectory: &dir), dir.boolValue { return own }
        return (try? run("rev-parse", "--absolute-git-dir")).map { URL(fileURLWithPath: $0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? own
    }

    /// After a conflict automatic sync pauses, for every account that uses the folder, until a sync by hand succeeds.
    var paused: Bool {
        get { FileManager.default.fileExists(atPath: gitDir.appendingPathComponent("backupmanager.paused").path) }
        nonmutating set {
            let f = gitDir.appendingPathComponent("backupmanager.paused")
            if newValue { FileManager.default.createFile(atPath: f.path, contents: nil) } else { try? FileManager.default.removeItem(at: f) }
        }
    }

    private func count(_ range: String) throws -> Int { Int(try run("rev-list", "--count", range).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 }
    var hasUpstream: Bool { (try? run("rev-parse", "--verify", "-q", "@{u}")) != nil }
    var somethingToSend: Bool { let s = status(); return s.changes > 0 || s.ahead > 0 }

    /// The data on GitHub, as last fetched, was written by a newer app that this one must not mix with.
    var needsNewerApp: Bool {
        guard let text = show("@{u}:data-format.json") else { return false }
        let v = (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["version"] as? Int
        return (v ?? .max) > dataFormat                 // a file that can't be read is not from this version either
    }
    func checkFormat() throws {
        if needsNewerApp { throw AppError("Update Backup Manager on this Mac: the data on GitHub is from a newer version. Nothing was sent or received.") }
    }

    /// A sync cut short (crash, power off) can leave a rebase half done or git's lock file: back to the state before it.
    /// What the folder held is kept as refs/backup/. To be called before anything is written.
    func recover() {
        let fm = FileManager.default, dir = gitDir
        func leftover() -> Bool { ["rebase-merge", "rebase-apply"].contains { fm.fileExists(atPath: dir.appendingPathComponent($0).path) } }
        let index = dir.appendingPathComponent("index.lock")
        guard leftover() || fm.fileExists(atPath: index.path) else { return }
        let l = DataLock.of(root); l.lock(); defer { l.unlock() }     // a sync that is running now ends first
        if let t = (try? fm.attributesOfItem(atPath: index.path))?[.modificationDate] as? Date, t.timeIntervalSinceNow < -120 { try? fm.removeItem(at: index) }
        guard leftover() else { return }
        func one(_ a: String...) -> String? { (try? runCommand(Self.exe, ["-c", "safe.directory=\(root.path)"] + a, cwd: root)).flatMap { $0.status == 0 ? $0.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil } }
        if one("add", "-A", "--", "data") != nil, let tree = one("write-tree"), let c = one("commit-tree", tree, "-p", "HEAD", "-m", "Data folder when an interrupted sync was undone") {
            _ = one("update-ref", "refs/backup/interrupted-\(isoNow().replacingOccurrences(of: ":", with: ""))", c)
        }
        if one("rebase", "--abort") == nil, one("symbolic-ref", "-q", "HEAD") != nil { _ = one("rebase", "--quit") }
    }

    /// Commit, pull (rebase) and push. Returns whether something came in.
    func synchronize(push: Bool, _ run: SyncRun, mayPull: () -> Bool) throws -> Bool {
        guard isRepo else { throw AppError("The data folder is not a git repository.") }
        let one = DataLock.of(root, "backupmanager-sync"); one.lock(); defer { one.unlock() }
        SyncRun.current = run; defer { SyncRun.current = nil }
        recover()
        commitData("Update drive data")
        try run.git(self, ["fetch", "-q"], reserve: 1.5)
        try checkFormat()
        let behind = try count("HEAD..@{u}")
        if behind > 0 {
            guard mayPull() else { throw SyncPostponed() }
            let l = DataLock.of(root); l.lock(); defer { l.unlock() }      // no one writes while files are being replaced
            commitData("Update drive data")
            do { try run.git(self, ["rebase", "-q", "--autostash", "@{u}"], reserve: 0.8) }
            catch {
                let conflict = !((try? self.run("diff", "--name-only", "--diff-filter=U")) ?? "").isEmpty
                let undo = SyncRun(limit: 60, stoppable: false)       // quitting stops the sync, not the way back
                SyncRun.current = undo
                _ = try? undo.git(self, ["rebase", "--abort"], reserve: 0)
                guard conflict else { throw error }
                paused = true
                throw SyncConflict(detail: error.localizedDescription)
            }
        }
        if push, try count("@{u}..HEAD") > 0 { try run.git(self, ["push", "-q"], reserve: 0.4) }
        return behind > 0
    }

    /// The Sync button.
    func sync() throws -> String {
        _ = try synchronize(push: true, SyncRun(limit: 1800), mayPull: { true })
        return "Synced"
    }
}

extension API {
    /// Sync, Merge or Use GitHub's Data, started by the user: once it succeeds, automatic sync goes on.
    func byHand(_ f: () throws -> String) throws -> String {
        SyncRun.current?.stop()                        // an automatic one, maybe waiting for an answer: this one takes over
        let m = try f()
        git.paused = false
        autoSync?.error = nil
        return m
    }
}

/// When to sync by itself. Used on the main thread; the work is done on its own queue.
final class AutoSync: @unchecked Sendable {
    enum Mode: String, CaseIterable {
        case both, receive, off
        var title: String { switch self { case .both: "Sends Too"; case .receive: "Only Receives"; case .off: "Off" } }
        static var current: Mode {
            get { UserDefaults.standard.string(forKey: "automaticSync").flatMap(Mode.init) ?? .both }
            set { UserDefaults.standard.set(newValue.rawValue, forKey: "automaticSync") }
        }
    }
    enum Reason { case opening, comingBack, leaving, taskEnded, postponed }
    private enum Outcome { case nothing, done(Bool), postponed, failed(String) }

    /// Only the installed app syncs by itself: not a development build, a scratch folder or a snapshot, unless a test asks for it.
    nonisolated(unsafe) static var scratch = false
    static var enabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["BM_AUTOSYNC"] == "1" || (Bundle.main.bundleIdentifier != nil && !scratch && env["BM_DEBUG"] == nil)
    }

    private unowned let api: API
    private let queue = DispatchQueue(label: "autosync", qos: .utility)
    private var running = false, waiting = false, wasBusy = false, quitting = false
    private var lastSync = Date(), lastFailure = Date.distantPast
    private var timer: Timer?
    private let errorLock = NSLock()
    private var lastError: String?
    /// The last automatic sync's error, shown small in the status line.
    var error: String? {
        get { errorLock.lock(); defer { errorLock.unlock() }; return lastError }
        set { errorLock.lock(); lastError = newValue; errorLock.unlock() }
    }
    /// Asks the page whether a reload would lose something the user is editing.
    var editing: (@escaping (Bool) -> Void) -> Void = { $0(false) }
    /// After a sync: whether data came in.
    var onDone: (Bool) -> Void = { _ in }

    init(api: API) {
        self.api = api
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            guard let self, self.waiting, !self.api.isBusy else { return }
            self.request(.postponed)
        }
    }
    func close() { quitting = true; timer?.invalidate() }

    func request(_ why: Reason) {
        guard Self.enabled, !quitting, Mode.current != .off else { return }
        if why == .comingBack && Date().timeIntervalSince(lastSync) < 60 || why == .leaving && Date().timeIntervalSince(lastFailure) < 60 { return }
        guard !running else { if why != .comingBack { waiting = true }; return }
        running = true
        let api = api, why = waiting ? .postponed : why       // changes from other Macs still wait: not only what is to be sent
        queue.async {
            let r = self.perform(api, why)
            DispatchQueue.main.async {
                self.running = false
                if ProcessInfo.processInfo.environment["BM_DEBUG"] != nil { NSLog("autosync: %@ → %@", "\(why)", "\(r)") }
                switch r {
                case .nothing: if self.waiting { self.request(.postponed) }; return      // asked for while this one ran
                case .postponed: self.waiting = true; return
                case .done(let came): self.error = nil; self.lastSync = Date(); self.onDone(came)
                case .failed(let m): self.error = m; self.lastSync = Date(); self.lastFailure = Date(); self.onDone(false)
                }
            }
        }
        waiting = false
    }

    private func perform(_ api: API, _ why: Reason) -> Outcome {
        let git = api.git, sends = Mode.current == .both
        guard git.isRepo, git.hasUpstream, !git.paused else { return .nothing }
        if why == .leaving || why == .taskEnded { guard sends, git.somethingToSend else { return .nothing } }
        if api.isBusy { return .postponed }
        if why == .postponed && !mayPull(api) { return .postponed }
        do { return .done(try git.synchronize(push: sends, SyncRun(limit: 600), mayPull: { self.mayPull(api) })) }
        catch is SyncPostponed { return .postponed }
        catch is SyncConflict { return .done(false) }        // the page says it (paused)
        catch { return .failed(Self.short(error.localizedDescription)) }
    }

    private func mayPull(_ api: API) -> Bool {
        if api.isBusy { return false }
        final class Box: @unchecked Sendable { var editing = true }
        let box = Box(), answered = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { self.editing { box.editing = $0; answered.signal() } }
        return answered.wait(timeout: .now() + 3) == .success && !box.editing
    }

    /// The line of git's output that says what went wrong.
    private static func short(_ text: String) -> String {
        let lines = text.split(separator: "\n").map(String.init)
        let l = lines.first { $0.hasPrefix("fatal:") || $0.hasPrefix("error:") || $0.hasPrefix("ssh:") } ?? lines.first ?? "failed"
        return String(l.replacingOccurrences(of: "fatal: ", with: "").replacingOccurrences(of: "error: ", with: "").prefix(160))
    }

    /// A scan or check started or ended.
    func tasksChanged() {
        let busy = api.isBusy; defer { wasBusy = busy }
        guard wasBusy, !busy else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.request(self.waiting ? .postponed : .taskEnded)
        }
    }

    // MARK: Quitting

    var hasQuitWork: Bool { SyncRun.current != nil || Self.enabled && Mode.current == .both }

    /// Pauses and saves running reads first, for as long as that takes; then sends what is left, 5 s at most.
    func quit(then done: @escaping () -> Void) {
        close()
        let api = api
        DispatchQueue.global(qos: .userInitiated).async {
            SyncRun.current?.stop()
            api.stopAll()
            let git = api.git, run = SyncRun(limit: 5), over = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                while SyncRun.current != nil { usleep(20_000) }       // the one just stopped: its git must be gone before the app is
                if Self.enabled, Mode.current == .both, !api.isBusy, git.isRepo, git.hasUpstream, !git.paused, git.somethingToSend {
                    _ = try? git.synchronize(push: true, run, mayPull: { true })
                }
                over.signal()
            }
            if over.wait(timeout: .now() + 5) == .timedOut { run.kill(); SyncRun.current?.kill() }
            // Not through the main queue: when the quit itself began in a block of that queue (Update.relaunch), the app is
            // still inside it, waiting for this answer, and a second block would never run.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), [CFRunLoopMode.commonModes.rawValue, RunLoop.Mode.modalPanel.rawValue as CFString] as CFArray, done)
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }
}

// MARK: - In the app

extension AppDelegate {
    func startAutoSync(_ api: API) {
        let s = AutoSync(api: api)
        s.editing = { [weak self] answer in
            guard let web = self?.webView, NSApp.modalWindow == nil else { return answer(true) }
            web.evaluateJavaScript("!!(window.pageEditing && window.pageEditing())") { r, _ in answer(r as? Bool ?? true) }
        }
        s.onDone = { [weak self] came in
            if came { self?.notifyPage() } else { self?.webView?.evaluateJavaScript("window.onSyncDone && window.onSyncDone(); 0") }
        }
        api.autoSync = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak s] in s?.request(.opening) }
    }

    func applicationDidBecomeActive(_ note: Notification) {
        api?.autoSync?.request(.comingBack)
        webView?.evaluateJavaScript("window.onComingBack && window.onComingBack(); 0")
    }
    func applicationDidResignActive(_ note: Notification) { api?.autoSync?.request(.leaving) }

    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard let s = api?.autoSync, s.hasQuitWork else { return .terminateNow }
        s.quit { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    func autoSyncMenu() -> NSMenuItem {
        let host = NSMenuItem(title: "Automatic Sync", action: nil, keyEquivalent: ""), menu = NSMenu(title: "Automatic Sync")
        for m in AutoSync.Mode.allCases {
            let i = NSMenuItem(title: m.title, action: #selector(setAutoSync(_:)), keyEquivalent: "")
            i.representedObject = m.rawValue
            i.state = m == AutoSync.Mode.current ? .on : .off
            menu.addItem(i)
        }
        host.submenu = menu
        return host
    }

    @objc func setAutoSync(_ sender: NSMenuItem) {
        guard let m = (sender.representedObject as? String).flatMap(AutoSync.Mode.init) else { return }
        AutoSync.Mode.current = m
        sender.menu?.items.forEach { $0.state = $0 === sender ? .on : .off }
        api?.autoSync?.request(.opening)
    }
}
