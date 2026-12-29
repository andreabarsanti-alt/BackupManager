import AppKit
import Foundation

/// Updates from the app's GitHub releases (tags `v<major>.<minor>.<patch>`, asset `BackupManager.zip`).
/// Check: the GitHub API without sign-in (public repository); if the repository is private, the Mac's git
/// sign-in (keychain) is used instead. Download & Install: the release zip replaces the app in /Applications
/// (an administrator password is asked only when the installed copy belongs to someone else), then the app
/// restarts.
struct UpdateInfo: Encodable {
    var current: String
    var latest: String?
    var newer: Bool
    var url: String?                 // release page on GitHub
    var notes: String?               // the release notes
    var download: String?            // the release zip (API asset URL)
    var checkedAt: String
    var error: String?
}

enum Update {
    static let repo = "andreabarsanti-alt/BackupManager"
    static let asset = "BackupManager.zip"
    static let appName = "Backup Manager.app"
    static var releasesPage: URL { URL(string: "https://github.com/\(repo)/releases/latest")! }
    private static var token: String?    // set when the repository needed a sign-in

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    static func parse(_ v: String) -> [Int]? {
        let s = v.hasPrefix("v") ? String(v.dropFirst()) : v
        let parts = s.split(separator: ".").map { Int($0) }
        guard parts.count == 3, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.map { $0! }
    }

    /// Blocking; call off the main thread.
    static func check() -> UpdateInfo {
        var info = UpdateInfo(current: currentVersion, newer: false, checkedAt: isoNow())
        if AutoSync.scratch { return info }
        var (data, code, err) = get(URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!, token: nil, accept: "application/vnd.github+json")
        if code == 404 || code == 401, let t = gitToken() {
            token = t
            (data, code, err) = get(URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!, token: t, accept: "application/vnd.github+json")
        }
        guard code == 200, let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else {
            info.error = err.map { "GitHub not reachable (\($0))" }
                ?? (code == 404 ? "no release found (or the repository is private and this account isn't signed in to GitHub)" : "GitHub answered HTTP \(code)")
            return info
        }
        info.latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        info.url = json["html_url"] as? String
        info.notes = (json["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        info.download = (json["assets"] as? [[String: Any]])?.first { $0["name"] as? String == asset }?["url"] as? String
        if let cur = parse(currentVersion), let l = parse(tag) { info.newer = cur.lexicographicallyPrecedes(l) }
        return info
    }

    /// Downloads the release zip and puts the app in /Applications. Blocking; returns the installed app.
    static func install(_ info: UpdateInfo) throws -> URL {
        guard let d = info.download, let url = URL(string: d) else { throw AppError("The release has no \(asset).") }
        let (data, code, err) = get(url, token: token, accept: "application/octet-stream", timeout: 600)
        guard code == 200, let data else { throw AppError("Download failed (\(err ?? "HTTP \(code)")).") }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("update-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        let zip = tmp.appendingPathComponent(asset)
        try data.write(to: zip)
        guard run("/usr/bin/ditto", ["-x", "-k", zip.path, tmp.path]) == 0 else { throw AppError("Could not unzip \(asset).") }
        let new = tmp.appendingPathComponent(appName)
        guard fm.fileExists(atPath: new.appendingPathComponent("Contents/Info.plist").path) else { throw AppError("\(asset) has no \(appName).") }
        let dest = URL(fileURLWithPath: "/Applications").appendingPathComponent(appName)
        let replaceable = !fm.fileExists(atPath: dest.path) || fm.isWritableFile(atPath: dest.appendingPathComponent("Contents").path)
        if replaceable {
            let old = dest.deletingLastPathComponent().appendingPathComponent(".\(appName).old")
            try? fm.removeItem(at: old)
            if fm.fileExists(atPath: dest.path) { try fm.moveItem(at: dest, to: old) }
            do { try fm.moveItem(at: new, to: dest) } catch {
                if fm.fileExists(atPath: old.path) { try? fm.moveItem(at: old, to: dest) }
                throw AppError("Could not install in /Applications: \(error.localizedDescription)")
            }
            try? fm.removeItem(at: old)
        } else {
            // the installed copy belongs to another account (or root): replace it as administrator
            let q = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            let cmd = "rm -rf \(q(dest.path)) && /usr/bin/ditto \(q(new.path)) \(q(dest.path))"
            let script = "do shell script \"\(cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
            guard run("/usr/bin/osascript", ["-e", script]) == 0 else { throw AppError("Installing needs an administrator password (cancelled or refused).") }
        }
        try? fm.removeItem(at: tmp)
        return dest
    }

    /// Opens `app` once this process has quit, then quits.
    static func relaunch(_ app: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"", app.path]
        try? p.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
    }

    private static func get(_ url: URL, token: String?, accept: String, timeout: Double = 15) -> (Data?, Int, String?) {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue(accept, forHTTPHeaderField: "Accept")
        req.setValue("\(appName)-update", forHTTPHeaderField: "User-Agent")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let done = DispatchSemaphore(value: 0)
        var out: (Data?, Int, String?) = (nil, 0, nil)
        URLSession.shared.dataTask(with: req) { d, r, e in
            out = (d, (r as? HTTPURLResponse)?.statusCode ?? 0, e?.localizedDescription)
            done.signal()
        }.resume()
        done.wait()
        return out
    }

    /// The Mac's GitHub sign-in as git keeps it (only with the developer tools, else /usr/bin/git asks to install them).
    private static func gitToken() -> String? {
        guard FileManager.default.fileExists(atPath: "/Library/Developer/CommandLineTools/usr/bin/git")
                || FileManager.default.fileExists(atPath: "/Applications/Xcode.app/Contents/Developer/usr/bin/git") else { return nil }
        let p = Process(), inp = Pipe(), outp = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git"); p.arguments = ["credential", "fill"]
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"; env["GIT_ASKPASS"] = "/usr/bin/false"; env["SSH_ASKPASS"] = "/usr/bin/false"
        p.environment = env
        p.standardInput = inp; p.standardOutput = outp; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        inp.fileHandleForWriting.write(Data("protocol=https\nhost=github.com\n\n".utf8))
        try? inp.fileHandleForWriting.close()
        let s = String(decoding: outp.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return s.split(separator: "\n").first { $0.hasPrefix("password=") }.map { String($0.dropFirst(9)) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func run(_ exe: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
