import Foundation
import Security

// The Assistant column: a language model that looks things up in the app and asks to change them. This file and assistant.js
// are the same in PhotoCatalog, BackupManager and AudioManager, but for the app's name below: change all three together.
// The conversation is in the page; what the model can do in this app is in assistant-tools.js. Here: who answers, and the requests to it.

enum Assistant {
    private static let app = "BackupManager"

    struct Settings: Codable, Equatable {
        /// "cli": Claude Code on this Mac, on the user's claude.ai plan. "openai": any service, or a model on this Mac, that takes OpenAI's chat completions.
        var kind = "cli"
        var base = ""               // the service's address; none for "cli"
        var model = "claude-opus-5-6"
    }
    private static let key = "assistant", service = app + " Assistant"
    /// ASSISTANT_TEST='{"kind":…,"base":…,"model":…}' (environment): this service, without the settings and the Keychain. The same with --port, AudioManager's test mode.
    private static let test: Settings? = ProcessInfo.processInfo.environment["ASSISTANT_TEST"].flatMap { try? JSONDecoder().decode(Settings.self, from: Data($0.utf8)) }
        ?? (CommandLine.arguments.contains("--port") ? Settings() : nil)

    static var settings: Settings {
        get { test ?? UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) } ?? Settings() }
        set { if test == nil, let d = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(d, forKey: key) } }
    }

    /// The settings as they are kept, or why they can't be used: a key never goes over plain http, but to this Mac.
    static func check(_ s: Settings) throws -> Settings {
        var s = s
        s.base = s.base.trimmingCharacters(in: .whitespacesAndNewlines); while s.base.hasSuffix("/") { s.base.removeLast() }
        s.model = s.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ["cli", "openai"].contains(s.kind) else { throw AppError("Unknown kind of service.") }
        guard !s.model.isEmpty, !s.model.hasPrefix("-") else { throw AppError("Type the model's name.") }
        if s.kind == "cli" { s.base = ""; return s }
        guard let u = URL(string: s.base), let host = u.host, u.user == nil, u.query == nil else { throw AppError("Type the address of the service, such as http://localhost:11434/v1") }
        guard u.scheme == "https" || (u.scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(host)) else { throw AppError("The address must start with https:// (http:// only for this Mac).") }
        return s
    }

    // MARK: key, one for each address: a key is never sent to another service

    private static func query(_ base: String) -> [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: base] }
    static func hasKey(_ base: String) -> Bool { test == nil && SecItemCopyMatching(query(base) as CFDictionary, nil) == errSecSuccess }
    private static func readKey(_ base: String) throws -> String? {
        if test != nil { return nil }
        var q = query(base), out: CFTypeRef?
        q[kSecReturnData] = true
        let r = SecItemCopyMatching(q as CFDictionary, &out)
        if r == errSecItemNotFound { return nil }
        guard r == errSecSuccess, let d = out as? Data else { throw AppError("The key could not be read from the Keychain: \(SecCopyErrorMessageString(r, nil) as String? ?? "\(r)")") }
        return String(decoding: d, as: UTF8.self)
    }
    /// Empty: forgets it.
    static func setKey(_ k: String, _ base: String) throws {
        guard test == nil else { return }
        SecItemDelete(query(base) as CFDictionary)
        if k.isEmpty { return }
        var q = query(base)
        q[kSecValueData] = Data(k.utf8)
        let r = SecItemAdd(q as CFDictionary, nil)
        guard r == errSecSuccess else { throw AppError("The key could not be saved in the Keychain: \(SecCopyErrorMessageString(r, nil) as String? ?? "\(r)")") }
    }

    // MARK: Claude Code

    private static var process: Process?
    private static var program: String? {
        ["\(NSHomeDirectory())/.local/bin/claude", "\(NSHomeDirectory())/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"].first(where: FileManager.default.isExecutableFile(atPath:))
    }

    /// Runs it with nothing of this app's environment: a key there would be used, and billed, in place of the plan.
    private static func run(_ exe: String, _ args: [String], input: Data = Data(), stops mine: Int? = nil) throws -> Data {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(app + "-" + UUID().uuidString)     // empty: no project of the user's is read
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("input"); try input.write(to: file)
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: exe); p.arguments = args; p.currentDirectoryURL = dir
        p.environment = ["HOME": NSHomeDirectory(), "USER": NSUserName(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8"]
        p.standardInput = try FileHandle(forReadingFrom: file); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        if let mine {      // started and made known in one step, so that a stop can't fall between
            lock.lock(); defer { lock.unlock() }
            if stops != mine { throw AppError("Stopped.") }
            try p.run(); process = p
        } else { try p.run() }
        let late = DispatchWorkItem { p.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + (mine == nil ? 20 : 600), execute: late)
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); late.cancel()
        if mine != nil { lock.lock(); process = nil; lock.unlock() }
        return d
    }

    /// The claude.ai plan it is signed in with ("pro"…), or why it can't be used. With a key, or a Console sign-in, each request would be billed: refused.
    static func plan() throws -> String {
        guard let program else { throw AppError("Claude Code is not on this Mac. Install it and sign in with your claude.ai account, or choose another service.") }
        let j = (try? JSONSerialization.jsonObject(with: run(program, ["auth", "status"]))) as? [String: Any]
        guard j?["loggedIn"] as? Bool == true else { throw AppError("Claude Code is not signed in on this Mac, so nothing was sent. Run “claude auth login” in Terminal, then try again.") }
        guard j?["authMethod"] as? String == "claude.ai", j?["apiProvider"] as? String == "firstParty" else { throw AppError("Claude Code is not signed in with a claude.ai plan, so this could be billed: nothing was sent.") }
        return j?["subscriptionType"] as? String ?? "claude.ai"
    }

    /// Until when the plan is used up while claude.ai may go on at extra cost ("extra usage"): nothing is sent before.
    private static var usedUp: Date? {
        get { UserDefaults.standard.object(forKey: "assistantUsedUp") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "assistantUsedUp") }
    }
    private static let noExtra = "Your Claude plan's limit is reached, or nearly. The assistant stopped, so that no extra usage is billed. Try again after "
    /// What Claude Code says of the limits with each answer.
    private static func noteLimits(_ i: [String: Any]) {
        let windows = (i["unifiedWindows"] as? [String: [String: Any]] ?? [:]).values
        let full = windows.filter { ($0["utilization"] as? Double ?? 0) >= 0.95 }, extra = i["isUsingOverage"] as? Bool == true
        guard extra || (!full.isEmpty && i["overageStatus"] as? String != "rejected") else { return }
        let reset = (full.compactMap { $0["resetsAt"] as? Double } + (full.isEmpty ? [i["resetsAt"] as? Double].compactMap { $0 } : [])).max()
        usedUp = reset.map { Date(timeIntervalSince1970: $0) } ?? Date().addingTimeInterval(3600)
    }

    /// One answer from Claude Code, without its tools, the user's settings or a saved session.
    private static func ask(_ s: Settings, _ body: [String: Any], _ mine: Int) throws -> String {
        if let u = usedUp { if u > Date() { throw AppError(noExtra + DateFormatter.localizedString(from: u, dateStyle: .short, timeStyle: .short) + ".") }; usedUp = nil }
        _ = try plan()
        let schema = String(decoding: try JSONSerialization.data(withJSONObject: body["schema"] ?? [:]), as: UTF8.self)
        let d = try run(program!, ["-p", "--model", s.model, "--effort", "medium", "--tools", "", "--safe-mode", "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence",
                                   "--system-prompt", body["system"] as? String ?? "", "--verbose", "--output-format", "stream-json", "--json-schema", schema],
                        input: Data((body["prompt"] as? String ?? "").utf8), stops: mine)
        if stopped(mine) { throw AppError("Stopped.") }
        let lines = d.split(separator: UInt8(ascii: "\n")).compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        for l in lines { if let i = l["rate_limit_info"] as? [String: Any] { noteLimits(i) } }
        let j = lines.last { $0["type"] as? String == "result" }
        guard let j, j["is_error"] as? Bool != true, let o = j["structured_output"] as? [String: Any] else {
            throw AppError("Claude Code gave no answer" + ((j?["result"] as? String).flatMap { $0.isEmpty ? nil : ": \($0.prefix(500))" } ?? "."))
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self)
    }

    // MARK: requests

    /// A redirect is not followed: the key would go with it.
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 600; c.timeoutIntervalForResource = 900
        return URLSession(configuration: c, delegate: NoRedirect(), delegateQueue: nil)
    }()
    private static let lock = NSLock()
    private static var running: URLSessionTask?, stops = 0
    private static func stopped(_ mine: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return stops != mine }

    static func stop() { lock.lock(); stops += 1; let t = running, p = process; lock.unlock(); t?.cancel(); p?.terminate() }

    /// One request with the conversation (`body`, in the service's own format); the answer as it came. Waits: not on the main thread.
    static func send(_ body: [String: Any]) throws -> String {
        lock.lock(); let mine = stops; lock.unlock()
        let s = try check(settings)
        if s.kind == "cli" { return try ask(s, body, mine) }
        let key = try readKey(s.base)
        guard let url = URL(string: s.base + "/chat/completions") else { throw AppError("The service's address is not valid.") }
        var req = URLRequest(url: url), body = body
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        body["model"] = s.model
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        for attempt in 0... {
            let done = DispatchSemaphore(value: 0)
            var out: (Data?, HTTPURLResponse?, Error?) = (nil, nil, nil)
            let t = session.dataTask(with: req) { out = ($0, $1 as? HTTPURLResponse, $2); done.signal() }
            lock.lock()
            if stops != mine { lock.unlock(); throw AppError("Stopped.") }
            running = t; lock.unlock()
            t.resume(); done.wait()
            lock.lock(); running = nil; lock.unlock()
            if stopped(mine) { throw AppError("Stopped.") }
            if let e = out.2 { throw AppError("\(url.host ?? "The service") could not be reached: \(e.localizedDescription)") }
            let code = out.1?.statusCode ?? 0, data = out.0 ?? Data()
            if code == 200 { return String(decoding: data, as: UTF8.self) }
            if [429, 500, 502, 503, 529].contains(code), attempt < 2 {
                let wait = Double(out.1?.value(forHTTPHeaderField: "retry-after") ?? "") ?? Double(2 << attempt)
                if wait <= 30 { Thread.sleep(forTimeInterval: max(1, wait)); continue }
            }
            let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], said = (j?["error"] as? [String: Any])?["message"] as? String ?? j?["error"] as? String
            throw AppError(code == 401 ? "\(url.host ?? "The service") does not accept the key: check it in the assistant's settings." : "\(url.host ?? "The service") answered \(code)" + (said.map { ": \($0.prefix(500))" } ?? "."))
        }
        throw AppError("No answer.")
    }

    /// Requests from the page: assistant/<what>. Answers JSON.
    static func request(_ method: String, _ what: String, _ body: [String: Any]) throws -> String {
        switch what {
        case "settings":
            if method == "POST" {
                let s = try check(.init(kind: body["kind"] as? String ?? "", base: body["base"] as? String ?? "", model: body["model"] as? String ?? ""))
                // no key typed: the one saved stays
                if s.kind == "cli" {} else if body["forget"] as? Bool == true { try setKey("", s.base) }
                else if let k = (body["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty { try setKey(k, s.base) }
                settings = s
            }
            let s = settings
            var j: [String: Any] = ["kind": s.kind, "base": s.base, "model": s.model, "has_key": s.kind != "cli" && hasKey(s.base), "ready": true, "default_model": Settings().model]
            if s.kind == "cli" { do { j["plan"] = try plan() } catch { j["problem"] = error.localizedDescription; j["ready"] = false } }
            return String(decoding: try JSONSerialization.data(withJSONObject: j, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        case "send": return try send(body)
        case "stop": stop(); return #"{"ok":true}"#
        default: throw AppError("Unknown request assistant/\(what)")
        }
    }
}
