import Foundation

/// Checks for a newer release. Releases are git tags `v<major>.<minor>.<patch>` on the app's code repository,
/// which is private: `git ls-remote` reaches it with the Mac's GitHub sign-in (the keychain, as Sync uses),
/// so no anonymous GitHub API. Downloading happens on the release page in the browser.
struct UpdateInfo: Encodable {
    var current: String
    var latest: String?
    var newer: Bool
    var url: String?                 // release page on GitHub
    var notes: String?               // the tag's message
    var checkedAt: String
    var error: String?
}

enum Update {
    static let repo = "https://github.com/andreabarsanti-alt/BackupManager"
    static var releasesPage: URL { URL(string: "\(repo)/releases/latest")! }

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    static func parse(_ v: String) -> [Int]? {
        let s = v.hasPrefix("v") ? String(v.dropFirst()) : v
        let parts = s.split(separator: ".").map { Int($0) }
        guard parts.count == 3, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.map { $0! }
    }

    static func check() -> UpdateInfo {
        let current = currentVersion
        var info = UpdateInfo(current: current, newer: false, checkedAt: isoNow())
        guard let r = try? runCommand(Git.exe, ["ls-remote", "--tags", "--refs", repo + ".git", "v*"]), r.status == 0 else {
            info.error = "Could not reach the app's repository on GitHub. It is private: this Mac account needs to be signed in to GitHub (as for Sync)."
            return info
        }
        let tags = r.output.split(separator: "\n").compactMap { $0.split(separator: "/").last.map(String.init) }
        guard let latest = tags.compactMap({ t in parse(t).map { (t, $0) } }).max(by: { $0.1.lexicographicallyPrecedes($1.1) }) else { return info }
        info.latest = String(latest.0.dropFirst())
        info.url = "\(repo)/releases/tag/\(latest.0)"
        if let cur = parse(current) { info.newer = cur.lexicographicallyPrecedes(latest.1) }
        if info.newer { info.notes = notes(latest.0) }
        return info
    }

    /// The tag's message (the release notes): fetch just that tag into a throwaway repository.
    static func notes(_ tag: String) -> String? {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("update-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard (try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)) != nil,
              (try? runCommand(Git.exe, ["init", "-q"], cwd: tmp))?.status == 0,
              (try? runCommand(Git.exe, ["fetch", "-q", "--depth=1", "--no-tags", repo + ".git", "refs/tags/\(tag):refs/tags/\(tag)"], cwd: tmp))?.status == 0,
              let r = try? runCommand(Git.exe, ["tag", "-l", "--format=%(contents)", tag], cwd: tmp), r.status == 0 else { return nil }
        let s = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }
}
