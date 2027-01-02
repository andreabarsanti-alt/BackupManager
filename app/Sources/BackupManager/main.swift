import AppKit
import WebKit

/// Bridge: `window.webkit.messageHandlers.api.postMessage({method, path, body})` → Promise<JSON string>.
final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
    weak var app: AppDelegate?

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        if ProcessInfo.processInfo.environment["BM_DEBUG"] != nil { NSLog("bridge: %@", String(describing: message.body)) }
        guard let msg = message.body as? [String: Any], let method = msg["method"] as? String,
              let path = msg["path"] as? String, let api = app?.api
        else { return replyHandler(nil, "Bad request") }
        var body: [String: Any] = [:]
        if let s = msg["body"] as? String, let d = s.data(using: .utf8),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { body = o }
        DispatchQueue.global(qos: .userInitiated).async {
            let result: (Any?, String?)
            do { result = (try api.handle(method: method, path: path, body: body), nil) }
            catch { result = (nil, error.localizedDescription) }
            if ProcessInfo.processInfo.environment["BM_DEBUG"] != nil {
                NSLog("reply %@: %d chars, error %@", path, (result.0 as? String)?.count ?? -1, result.1 ?? "none")
            }
            DispatchQueue.main.async { replyHandler(result.0, result.1) }
        }
    }
}

/// Forwards page errors and console.error to the app's log (visible with `log stream` or in Terminal).
final class PageLog: NSObject, WKScriptMessageHandler {
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        NSLog("page: %@", String(describing: message.body))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKUIDelegate {
    var window: NSWindow!
    var webView: WKWebView!
    var api: API?
    let bridge = Bridge()
    let pageLog = PageLog()
    static let dataRootKey = "dataRoot"
    static let sharedData = URL(fileURLWithPath: "/Users/Shared/BackupManagerData")

    func applicationDidFinishLaunching(_ note: Notification) {
        buildMenu()
        bridge.app = self

        let ucc = WKUserContentController()
        ucc.addScriptMessageHandler(bridge, contentWorld: .page, name: "api")
        ucc.add(pageLog, name: "log")
        ucc.addUserScript(WKUserScript(source: """
            window.addEventListener("error", e => window.webkit.messageHandlers.log.postMessage(`${e.message} @${e.lineno}`));
            window.addEventListener("unhandledrejection", e => window.webkit.messageHandlers.log.postMessage(`unhandled: ${e.reason}`));
            const _ce = console.error; console.error = (...a) => { window.webkit.messageHandlers.log.postMessage(a.join(" ")); _ce(...a); };
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let conf = WKWebViewConfiguration()
        conf.userContentController = ucc
        webView = WKWebView(frame: .zero, configuration: conf)
        webView.setValue(false, forKey: "drawsBackground")
        webView.uiDelegate = self   // needed for the page's confirm()/alert() dialogs
        if #available(macOS 13.3, *) { webView.isInspectable = true }   // Safari > Develop menu

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 820),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Backup Manager"
        window.contentView = webView
        if !AutoSync.scratch { window.setFrameAutosaveName("Main") }
        if !window.setFrameUsingName("Main") { window.center() }
        window.delegate = self
        window.makeKeyAndOrderFront(nil)

        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] note in
                if n == NSWorkspace.didUnmountNotification, let u = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL { TrashFolder.unmounted(u.path) }
                Hardware.invalidate(); self?.notifyPage()
            }
        }
        ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleURL?.path == FreeFileSync.app else { return }
            // Its two processes end one after the other.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.webView?.evaluateJavaScript("window.onComingBack && window.onComingBack(); 0") }
        }
        Hardware.watch { [weak self] in DispatchQueue.main.async { self?.notifyPage() } }

        NSApp.activate(ignoringOtherApps: true)
        // `--data <folder>`: a scratch folder, not remembered (no automatic sync, no update check).
        let args = CommandLine.arguments
        if AutoSync.scratch {
            guard let i = args.firstIndex(of: "--data"), i + 1 < args.count, open(dataRoot: URL(fileURLWithPath: args[i + 1])) else { print("No such data folder"); exit(2) }
            return
        }
        if let saved = UserDefaults.standard.string(forKey: Self.dataRootKey), open(dataRoot: URL(fileURLWithPath: saved)) {
            return
        }
        // First launch in this account: use the folder shared by all accounts of this Mac, when there is one.
        if FileManager.default.fileExists(atPath: Self.sharedData.appendingPathComponent("data/disks.json").path), open(dataRoot: Self.sharedData) { return }
        chooseDataFolder(firstRun: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    /// A running surface read is paused (and saved) before quitting, so it can be resumed.
    func applicationWillTerminate(_ note: Notification) { api?.stopAll() }

    // MARK: Page dialogs

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = NSAlert(); a.messageText = message; a.runModal(); completionHandler()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let lines = message.components(separatedBy: "\n\n")
        let a = NSAlert()
        a.messageText = lines.first ?? message
        a.informativeText = lines.dropFirst().joined(separator: "\n\n")
        a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel")
        completionHandler(a.runModal() == .alertFirstButtonReturn)
    }

    // MARK: Data folder

    @discardableResult
    func open(dataRoot: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: dataRoot.path) else { return false }
        SharedFolder.prepare(dataRoot)
        Git(root: dataRoot).recover()
        api?.autoSync?.close()
        let a = API(db: Database(root: dataRoot), recover: true)
        a.onChange = { [weak self, weak a] in self?.notifyPage(); a?.autoSync?.tasksChanged() }
        api = a
        if Machine.chosenName == nil { askMachineName(firstRun: true) }
        adoptFolders()
        if !AutoSync.scratch { UserDefaults.standard.set(dataRoot.path, forKey: Self.dataRootKey) }
        loadPage()
        startAutoSync(a)
        return true
    }

    @objc func chooseDataFolderMenu(_ sender: Any?) { chooseDataFolder(firstRun: false) }

    func chooseDataFolder(firstRun: Bool) {
        let a = NSAlert()
        a.messageText = firstRun ? "Where is your backup data?" : "Change data folder"
        a.informativeText = "The backup data lives in a branch of your own private repository on GitHub. "
            + "Choose a folder where it is already checked out (e.g. BackupManagerData), or clone it from GitHub."
        a.addButton(withTitle: "Clone from GitHub…")
        a.addButton(withTitle: "Choose Folder…")
        a.addButton(withTitle: firstRun ? "Quit" : "Cancel")
        switch a.runModal() {
        case .alertFirstButtonReturn: cloneDataRepo(firstRun: firstRun)
        case .alertSecondButtonReturn:
            let p = NSOpenPanel()
            p.canChooseDirectories = true; p.canChooseFiles = false
            p.message = "Choose your BackupManagerData folder"
            if p.runModal() == .OK, let url = p.url {
                if !open(dataRoot: url) { chooseDataFolder(firstRun: firstRun) }
            } else if firstRun { chooseDataFolder(firstRun: true) }
        default: if firstRun { NSApp.terminate(nil) }
        }
    }

    func cloneDataRepo(firstRun: Bool) {
        let a = NSAlert()
        a.messageText = "Clone backup data"
        a.informativeText = "Your private data repository and the branch for Backup Manager."
        let (box, field, branchField) = repoFields(url: DataRepo.url, branch: DataRepo.branch)
        a.accessoryView = box
        a.addButton(withTitle: "Next…")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return chooseDataFolder(firstRun: firstRun) }

        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.message = "Choose where to put the BackupManagerData folder (/Users/Shared to share it with the Mac's other accounts)"
        p.prompt = "Clone Here"
        guard p.runModal() == .OK, let parent = p.url else { return chooseDataFolder(firstRun: firstRun) }
        let url = field.stringValue.trimmingCharacters(in: .whitespaces)
        DataRepo.url = url
        DataRepo.branch = branchField.stringValue.trimmingCharacters(in: .whitespaces)
        let dest = parent.appendingPathComponent("BackupManagerData")
        do {
            try Git.clone(url, into: dest)
            open(dataRoot: dest)
        } catch {
            alert("Clone failed", error.localizedDescription
                  + "\n\nFor a private repository, sign in to GitHub first (for example with `gh auth login` in Terminal).")
            chooseDataFolder(firstRun: firstRun)
        }
    }

    /// URL and branch fields for the data repository.
    func repoFields(url: String, branch: String) -> (NSView, NSTextField, NSTextField) {
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 56))
        let field = NSTextField(frame: NSRect(x: 0, y: 30, width: 420, height: 24))
        field.placeholderString = "https://github.com/you/your-data-repo.git"
        field.stringValue = url
        let branchField = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        branchField.placeholderString = "branch"
        branchField.stringValue = branch
        box.addSubview(field); box.addSubview(branchField)
        return (box, field, branchField)
    }

    /// Shows the data folder's repository and branch; changes the repository URL (e.g. after renaming it).
    @objc func editDataRepo(_ sender: Any?) {
        guard let root = api?.db.root else { return }
        let git = Git(root: root)
        let current = (try? git.run("remote", "get-url", "origin"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? DataRepo.url
        let branch = (try? git.run("rev-parse", "--abbrev-ref", "HEAD"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? DataRepo.branch
        let a = NSAlert()
        a.messageText = "Data repository"
        a.informativeText = "Where Sync pushes and pulls this data folder (\(root.path)); shared by every account that uses the folder. The branch is fixed for an existing folder."
        let (box, field, branchField) = repoFields(url: current, branch: branch)
        branchField.isEditable = false
        a.accessoryView = box
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let url = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { return }
        do {
            if url != current { _ = try git.run("remote", "set-url", "origin", url) }
            DataRepo.url = url; DataRepo.branch = branch
        } catch { alert("Could not change the repository", error.localizedDescription) }
    }

    // MARK: This Mac's name

    /// Asks for this Mac's name (shared by the Mac's apps and accounts). On a rename, this Mac's folders follow.
    func askMachineName(firstRun: Bool) {
        let a = NSAlert()
        a.messageText = firstRun ? "Name this Mac" : "This Mac's name"
        a.informativeText = "Mac folders are listed under the Mac they are on, and the data is shared by all your Macs. "
            + "Choose a name for this Mac; it is used by your apps and every account on this Mac. "
            + "A Mac that replaces another one can take its name, and with it its folders."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = Machine.name
        a.accessoryView = field
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: firstRun ? "Use “\(Machine.computerName)”" : "Cancel")
        DispatchQueue.main.async { a.window.makeFirstResponder(field) }
        let r = a.runModal()
        let old = Machine.name
        let new = r == .alertFirstButtonReturn ? field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) : (firstRun ? Machine.computerName : "")
        guard !new.isEmpty, new != Machine.chosenName else { return }
        if let others = api?.db.otherMachines()[new], !others.isEmpty, !others.contains(Machine.id) {
            let w = NSAlert()
            w.messageText = "Folders are already listed for a Mac named “\(new)”"
            w.informativeText = "Use this name only if this Mac replaces that one: its folders will then count as on this Mac."
            w.addButton(withTitle: "Use the Name"); w.addButton(withTitle: "Cancel")
            guard w.runModal() == .alertFirstButtonReturn else { return firstRun ? askMachineName(firstRun: true) : () }
        }
        do { try Machine.setName(new) } catch { return alert("Could not save the name", error.localizedDescription) }
        if !firstRun { adoptFolders(renamingFrom: old) }
    }

    @objc func editMachineName(_ sender: Any?) { askMachineName(firstRun: false) }

    /// This Mac's folders carry its current name (folders added before it had one, or before a rename).
    func adoptFolders(renamingFrom old: String? = nil) {
        guard let api, let changed = try? api.db.adoptFolders(renamingFrom: old), !changed.isEmpty else { return }
        api.git.commitData("Mac folders \(changed.sorted().joined(separator: ", ")) are on “\(Machine.name)”")
        notifyPage()
    }

    @objc func revealDataFolder(_ sender: Any?) {
        if let root = api?.db.root { NSWorkspace.shared.activateFileViewerSelecting([root]) }
    }

    // MARK: Page

    var webDir: URL {
        if let r = Bundle.main.resourceURL?.appendingPathComponent("web"),
           FileManager.default.fileExists(atPath: r.appendingPathComponent("index.html").path) { return r }
        // `swift run` during development: use the repo's visualizer/ folder.
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../visualizer").standardizedFileURL
    }

    /// `--route "#/set/<name>"` opens a given view at launch (useful for checking layouts).
    func loadPage() {
        if ProcessInfo.processInfo.environment["BM_DEBUG"] != nil {
            NSLog("loadPage: %@", webDir.path)
            DispatchQueue.main.asyncAfter(deadline: .now() + (Double(ProcessInfo.processInfo.environment["BM_WAIT"] ?? "6") ?? 6)) { [weak self] in
                self?.webView.evaluateJavaScript("location.href + ' | app=' + document.getElementById('app').innerHTML.length + ' | ' + document.body.innerText.slice(0,300)") { r, e in
                    NSLog("probe: %@ %@", String(describing: r), String(describing: e))
                    NSLog("frames: window %@ content %@ web %@ hidden %d", NSStringFromRect(self?.window.frame ?? .zero),
                          NSStringFromRect(self?.window.contentView?.frame ?? .zero), NSStringFromRect(self?.webView.frame ?? .zero),
                          self?.webView.isHidden == true ? 1 : 0)
                    let sel = ProcessInfo.processInfo.environment["BM_SCROLL"] ?? ""
                    self?.webView.evaluateJavaScript(sel.isEmpty ? "0" : "document.querySelector(\(String(reflecting: sel)))?.scrollIntoView(); 0") { _, _ in
                    self?.webView.takeSnapshot(with: nil) { img, err in
                        if let img, let tiff = img.tiffRepresentation {
                            try? tiff.write(to: URL(fileURLWithPath: NSTemporaryDirectory() + "bm-snapshot.tiff"))
                            NSLog("snapshot written %@", NSTemporaryDirectory() + "bm-snapshot.tiff")
                        } else { NSLog("snapshot failed %@", String(describing: err)) }
                    }
                    }
                }
            }
        }
        var url = webDir.appendingPathComponent("index.html")
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--route"), i + 1 < args.count,
           let withHash = URL(string: url.absoluteString + args[i + 1]) { url = withHash }
        webView.loadFileURL(url, allowingReadAccessTo: webDir)
    }

    @objc func reload(_ sender: Any?) { loadPage() }
    @objc func toggleAssistant(_ sender: Any?) { webView?.evaluateJavaScript("window.chat && window.chat.toggle(); 1") }

    @objc func showHelp(_ sender: NSMenuItem) {
        let topic = (sender.representedObject as? String) ?? ""
        webView?.evaluateJavaScript("location.hash = '#/help\(topic.isEmpty ? "" : "/" + topic)'")
        window?.makeKeyAndOrderFront(nil)
    }

    @objc func openReleases(_ sender: Any?) {
        NSWorkspace.shared.open(Update.releasesPage)
    }

    /// Downloads the release, replaces the app in /Applications and restarts it.
    func installUpdate(_ u: UpdateInfo) {
        DispatchQueue.global(qos: .userInitiated).async {
            do { Update.relaunch(try Update.install(u)) }
            catch {
                DispatchQueue.main.async {
                    let a = NSAlert(); a.messageText = "Could not install Backup Manager \(u.latest ?? "")"
                    a.informativeText = error.localizedDescription; a.runModal()
                }
            }
        }
    }

    @objc func checkForUpdates(_ sender: Any?) {
        DispatchQueue.global(qos: .userInitiated).async {
            let u = Update.check()
            DispatchQueue.main.async {
                let a = NSAlert()
                if u.newer, let latest = u.latest {
                    a.messageText = "Backup Manager \(latest) is available"
                    a.informativeText = "You have \(u.current).\n\n\(u.notes ?? "")"
                    a.addButton(withTitle: "Download & Install"); a.addButton(withTitle: "Later")
                    if a.runModal() == .alertFirstButtonReturn { self.installUpdate(u) }
                } else {
                    a.messageText = u.error != nil ? "Could not check for updates" : "Backup Manager is up to date"
                    a.informativeText = u.error ?? "Version \(u.current)\(u.latest.map { " (latest release: \($0))" } ?? "")."
                    a.runModal()
                }
            }
        }
    }

    func notifyPage() {
        webView?.evaluateJavaScript("window.onDrivesChanged && window.onDrivesChanged()")
    }

    func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }

    // MARK: Menu

    func buildMenu() {
        let main = NSMenu()
        func sub(_ title: String, _ items: [NSMenuItem]) {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let host = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            host.submenu = m
            main.addItem(host)
        }
        func item(_ t: String, _ a: Selector?, _ k: String = "", mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k)
            i.keyEquivalentModifierMask = mods
            return i
        }
        sub("Backup Manager", [
            item("About Backup Manager", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            item("Check for Updates…", #selector(checkForUpdates(_:))),
            .separator(),
            item("Change Data Folder…", #selector(chooseDataFolderMenu(_:))),
            item("Data Repository…", #selector(editDataRepo(_:))),
            autoSyncMenu(),
            item("Show Data Folder in Finder", #selector(revealDataFolder(_:))),
            item("This Mac's Name…", #selector(editMachineName(_:))),
            .separator(),
            item("Hide Backup Manager", #selector(NSApplication.hide(_:)), "h"),
            item("Quit Backup Manager", #selector(NSApplication.terminate(_:)), "q"),
        ])
        sub("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", mods: [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        sub("View", [item("Show or Hide the Assistant", #selector(toggleAssistant(_:)), "a", mods: [.command, .shift]), item("Reload", #selector(reload(_:)), "r")])
        sub("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        // Help: topics open the help page inside the app (#/help/<topic>).
        func topic(_ title: String, _ id: String, _ key: String = "") -> NSMenuItem {
            let i = item(title, #selector(showHelp(_:)), key)
            i.representedObject = id
            return i
        }
        sub("Help", [
            topic("Backup Manager Help", "", "?"),
            .separator(),
            topic("Other Accounts on This Mac", "accounts"),
            topic("Installing on Another Mac", "other-mac"),
            topic("Full Disk Access", "permissions"),
            topic("Where Is My Data?", "data"),
            topic("Privacy", "privacy"),
            topic("Drive Formats", "formats"),
            topic("How Copies Are Counted", "copies"),
            .separator(),
            item("Check for Updates…", #selector(checkForUpdates(_:))),
            item("Release Notes on GitHub", #selector(openReleases(_:))),
        ])
        NSApp.mainMenu = main
        NSApp.helpMenu = main.items.last?.submenu
    }
}

/// Headless use (data folder from the app's settings, or `--data <folder>`):
///   --print-connected       what macOS reports for each connected external disk (nothing recorded)
///   --print-disk <mount>    the same for the disk holding any mount point, e.g. / (nothing recorded)
///   --read <mount>          read and record the disk holding that mount point, commit
///   --read-all              read every connected external disk, record it and commit
///   --print-drives          the JSON the page receives
func runCLI() -> Never {
    let args = CommandLine.arguments
    func opt(_ k: String) -> String? { args.firstIndex(of: k).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
    func out<T: Encodable>(_ v: T) { print((try? String(decoding: JSON.encoder().encode(v), as: UTF8.self)) ?? "") }
    // --print-scan <folder>: list a folder the way a content scan does (records nothing).
    if let m = opt("--print-scan") {
        let r = Scanner.scan(mount: m, shouldStop: { false }, progress: { _, _, _ in })
        struct Out: Encodable { var files: Int; var folders: Int; var skipped: Skipped; var errors: [String]; var damaged: [String] }
        out(Out(files: r.files.count, folders: r.folders, skipped: r.skipped, errors: r.errors, damaged: r.damaged))
        print(Scanner.lines(r.files), terminator: ""); exit(0)
    }
    // --print-empty <folder>: its empty folders, as Volume content shows them (changes nothing).
    if let m = opt("--print-empty") { out(EmptyFolders.find(m)); exit(0) }
    // --print-space <volume>: space used, and what a scan leaves out (records nothing).
    if let m = opt("--print-space") {
        let r = Scanner.scan(mount: m, shouldStop: { false }, progress: { _, _, _ in })
        struct Out: Encodable { var used: Int64?; var listed: Int64; var places: [UnlistedPlace]?; var errors: [String] }
        out(Out(used: Space.used(m), listed: r.files.reduce(0) { $0 + $1.size }, places: Space.measure(m, r.unwalked, shouldStop: { false }, progress: { _, _ in }), errors: r.errors))
        exit(0)
    }
    // --print-changes <volume> <scan output> [<log> <entry>]: changes since a saved place; without one, prints the place now (test aid).
    if let i = args.firstIndex(of: "--print-changes"), i + 1 < args.count {
        guard i + 4 < args.count else { out(ChangeLog.point(args[i + 1])); exit(0) }
        let files = ((try? String(contentsOfFile: args[i + 2], encoding: .utf8)) ?? "").split(separator: "\n").compactMap { l -> FileEntry? in
            let c = l.components(separatedBy: "\t"); return c.count == 3 && Int64(c[1]) != nil ? FileEntry(path: c[0], size: Int64(c[1])!, mtime: Int64(c[2]) ?? 0) : nil }
        out(ChangeLog.check(args[i + 1], scannedAt: "", since: LogPoint(log: args[i + 3], event: args[i + 4]), used: nil) { FolderTree(files) }); exit(0)
    }
    // --print-libraries <primary folder> <copy folder>: their libraries compared, apart from the originals (records nothing).
    if let i = args.firstIndex(of: "--print-libraries"), i + 2 < args.count {
        func totals(_ m: String) -> [LibraryTotal] {
            let r = Scanner.scan(mount: m, shouldStop: { false }, progress: { _, _, _ in })
            return Libraries.measure(m, r.libraries, unwalked: r.unwalked, shouldStop: { false }, progress: { _, _ in }) ?? []
        }
        out(Libraries.compare(totals(args[i + 1]), totals(args[i + 2]))); exit(0)
    }
    // --print-checksums <folder> --data <folder>: checksum a folder the way a volume run does (test aid; uses id TEST).
    if let m = opt("--print-checksums"), let d = opt("--data") {
        let db = Database(root: URL(fileURLWithPath: d))
        let files = Scanner.scan(mount: m, shouldStop: { false }, progress: { _, _, _ in }).files
        var entries = db.checksums("TEST")
        var st = ChecksumState(volume: "TEST", volumeName: "TEST", device: "null", startedAt: isoNow(), updatedAt: isoNow(), status: "running",
                               index: 0, filesTotal: files.count, bytesTotal: files.reduce(0) { $0 + $1.size })
        // --state <file>: continue a saved run (test aid for resume)
        if let f = opt("--state"), let d = try? Data(contentsOf: URL(fileURLWithPath: f)), let s0 = try? JSON.decoder.decode(ChecksumState.self, from: d) { st = s0 }
        st.device = "null"      // /dev/null: always present, so the disconnect check passes in tests
        Checksummer.run(mount: m, files: files, entries: &entries, state: &st, shouldStop: { false }, progress: { _ in },
                        save: { _, e in try? db.saveChecksums("TEST", e) })
        print(Checksummer.summary(st)); out(st.mismatches.map(\.path)); exit(0)
    }
    // --test-timeout: a command that hangs is abandoned after its time limit (test aid)
    if args.contains("--test-timeout") {
        let t = Date()
        do { _ = try runCommand("/bin/sleep", ["30"], timeout: 2); print("finished?") } catch is TimedOut { print(String(format: "timed out after %.1f s", Date().timeIntervalSince(t))) } catch { print(error) }
        exit(0)
    }
    // --print-ffs <primary folder> <copy folder> <kind>: the FreeFileSync batch job for two folders (test aid; runs nothing)
    if let i = args.firstIndex(of: "--print-ffs"), i + 3 < args.count {
        func list(_ m: String) -> [FileEntry] { Scanner.scan(mount: m, shouldStop: { false }, progress: { _, _, _ in }).files }
        let p = list(args[i + 1]); var lists = SyncLists()
        _ = compareVolumes(p, list(args[i + 2])) { lists = $0 }
        if let j = FreeFileSync.jobs(primary: p, lists: lists).first(where: { $0.kind == args[i + 3] }) { print(FreeFileSync.xml(j, left: args[i + 1], right: args[i + 2], batch: true)) }
        exit(0)
    }
    // --test-share <folder> <parent/>: make a folder shared as if <parent/> were /Users/Shared/ (test aid)
    if let i = args.firstIndex(of: "--test-share"), i + 2 < args.count { SharedFolder.prepare(URL(fileURLWithPath: args[i + 1]), under: args[i + 2]); exit(0) }
    // --test-present <mount>: whether macOS still has the disk behind a mount point (asks the kernel only)
    if let m = opt("--test-present") { print(diskPresent(mount: m)); exit(0) }
    if args.contains("--watch-connected") {   // prints the connected volumes at each change, without mount notifications
        func show() {
            let disks = Hardware.connected()
            Hardware.shown(disks)
            print(isoNow(), disks.flatMap { d in d.volumes.map { "\(d.device) \($0.mount)" } }); fflush(stdout)
        }
        show(); Hardware.watch(show)
        while true { sleep(60) }
    }
    if args.contains("--print-connected") { out(Hardware.connected()); exit(0) }
    if let m = opt("--print-disk") {
        guard let d = Hardware.disk(at: m) else { print("\(m): no disk found"); exit(1) }
        out(d); exit(0)
    }
    guard let root = opt("--data") ?? UserDefaults.standard.string(forKey: AppDelegate.dataRootKey)
    else { print("No data folder: pass --data <folder>"); exit(2) }
    Git(root: URL(fileURLWithPath: root)).recover()
    let api = API(db: Database(root: URL(fileURLWithPath: root)))
    do {
        if let m = opt("--read") {
            guard let d = Hardware.disk(at: m) else { print("\(m): no disk found"); exit(1) }
            let id = try api.db.record(d)
            api.git.commitData("Read \(api.db.disks()[id]?.label ?? id)")
            print("Read: \(id)"); exit(0)
        }
        if args.contains("--read-all") { print("Read: " + (try api.read(device: nil)).joined(separator: ", ")); exit(0) }
        if args.contains("--print-drives") { out(api.drivesView()); exit(0) }
        // --print-super: every file's place in the Super drive, one line per entry: place, copies, real path (test aid).
        if args.contains("--print-super") {
            let t = try api.superTree()
            var text = ""
            for (i, e) in t.entries.enumerated() { text += "\(e.path)\t\(t.copies[i])\t\(e.holders[0].physical ?? e.path)\n" }
            FileHandle.standardOutput.write(Data(text.utf8)); exit(0)
        }
        // --api /api/... : what the page receives for one request.
        if let path = opt("--api") {
            // --post '<json>' sends a POST with that body instead (used for testing on a scratch data folder).
            // --post-file <file>: the same from a file (long lists).
            // --delete sends a DELETE.
            let given = opt("--post") ?? opt("--post-file").flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
            if given == nil, opt("--post-file") != nil { throw AppError("Can't read the request file.") }
            let post = given.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            let get = opt("--body").flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            print(try api.handle(method: args.contains("--delete") ? "DELETE" : post == nil ? "GET" : "POST", path: path, body: post ?? get ?? [:]))
            if post != nil, let e = api.waitForJobs() { print("Error: \(e)") }   // a scan or check it started runs to its end
            exit(0)
        }
    } catch { print(error.localizedDescription); exit(1) }
    print("Unknown option"); exit(2)
}

// Files in a data folder shared by several accounts must be writable by the group; git, started by the app, follows.
umask(0o002)

if ["--test-share", "--test-present", "--print-ffs", "--test-timeout", "--print-checksums", "--print-scan", "--print-empty", "--print-connected", "--watch-connected", "--print-disk", "--read", "--read-all", "--print-drives", "--print-super", "--print-space", "--print-changes", "--print-libraries", "--api"].contains(where: CommandLine.arguments.contains) { runCLI() }

// An unknown command-line option must not open the app by accident (Finder and `open` pass none of these).
if let o = CommandLine.arguments.dropFirst().first(where: { $0.hasPrefix("--") && $0 != "--route" && $0 != "--data" }) { print("Unknown option \(o)"); exit(2) }

AutoSync.scratch = CommandLine.arguments.contains("--data")
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
