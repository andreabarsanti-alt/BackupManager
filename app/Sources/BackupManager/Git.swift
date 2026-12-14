import Foundation

/// The data folder is a clone of one branch of your own private data repository (a setting: `DataRepo`;
/// the code is in the public BackupManager repository); recorded
/// data under data/ is committed after every change and synced (pull + push) on demand.
struct Git {
    let root: URL
    static let exe = "/usr/bin/git"

    /// The data folder may be shared by several accounts (e.g. /Users/Shared/BackupManagerData) and belong to
    /// another one; git refuses such a repository unless it is named as safe. Only this folder is.
    func run(_ args: String...) throws -> String {
        let r = try runCommand(Self.exe, ["-c", "safe.directory=\(root.path)"] + args, cwd: root)
        guard r.status == 0 else { throw AppError(r.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return r.output
    }

    var isRepo: Bool { (try? run("rev-parse", "--is-inside-work-tree")) != nil }

    struct Status: Encodable {
        var repo: Bool
        var branch: String?
        var remote: String?
        var changes: Int
        var ahead: Int
        var behind: Int
        var lastCommit: String?

        enum CodingKeys: String, CodingKey {
            case repo, branch, remote, changes, ahead, behind, lastCommit = "last_commit"
        }
    }

    func status() -> Status {
        guard isRepo else { return Status(repo: false, changes: 0, ahead: 0, behind: 0) }
        let lines = ((try? run("status", "--porcelain", "--branch", "--", "data")) ?? "").split(separator: "\n")
        var s = Status(repo: true, changes: max(0, lines.count - 1), ahead: 0, behind: 0)
        if let head = lines.first, head.hasPrefix("## ") {
            // "## main...origin/main [ahead 1, behind 2]"
            let h = head.dropFirst(3)
            let parts = h.components(separatedBy: "...")
            s.branch = parts.first?.components(separatedBy: " ").first
            if parts.count > 1 { s.remote = parts[1].components(separatedBy: " ").first }
            if let m = h.range(of: "ahead [0-9]+", options: .regularExpression) { s.ahead = Int(h[m].dropFirst(6)) ?? 0 }
            if let m = h.range(of: "behind [0-9]+", options: .regularExpression) { s.behind = Int(h[m].dropFirst(7)) ?? 0 }
        }
        s.lastCommit = try? run("log", "-1", "--format=%cI").trimmingCharacters(in: .whitespacesAndNewlines)
        return s
    }

    /// Commit whatever changed under data/. No-op when nothing changed or this is not a repo.
    func commitData(_ message: String) {
        guard isRepo else { return }
        let l = DataLock.of(root); l.lock(); defer { l.unlock() }
        _ = try? run("add", "-A", "--", "data")
        _ = try? run("commit", "-q", "-m", message, "--", "data")
    }

    /// Commit, pull (rebase) and push. Returns a short report.
    func sync() throws -> String {
        guard isRepo else { throw AppError("The data folder is not a git repository.") }
        let l = DataLock.of(root); l.lock(); defer { l.unlock() }      // no one writes while files are being pulled
        commitData("Update drive data")
        do {
            _ = try run("pull", "--rebase", "--autostash", "-q")
        } catch {
            _ = try? run("rebase", "--abort")
            throw AppError("Sync stopped: this Mac and GitHub both changed the same data. Nothing was changed locally. Use Merge to combine both, or Use GitHub's Data to drop this Mac's unsynced changes.\n\n\(error.localizedDescription)")
        }
        _ = try run("push", "-q")
        return "Synced"
    }

    static var dataBranch: String { DataRepo.branch }

    /// Clone only the data branch (the app's data folder).
    static func clone(_ url: String, into dest: URL) throws {
        let r = try runCommand(exe, ["clone", "-q", "--branch", dataBranch, "--single-branch", url, dest.path])
        guard r.status == 0 else { throw AppError(r.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

/// Where the data is synced: a private repository of your own and its branch for this app. Kept in this
/// account's preferences (no default URL: the code is public, the data repository is each user's own),
/// prefilled when cloning; changed with Backup Manager → Data Repository….
enum DataRepo {
    static let defaultBranch = "backupmanager"
    static var url: String {
        get { UserDefaults.standard.string(forKey: "dataRepository") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "dataRepository") }
    }
    static var branch: String {
        get { UserDefaults.standard.string(forKey: "dataBranch").flatMap { $0.isEmpty ? nil : $0 } ?? defaultBranch }
        set { UserDefaults.standard.set(newValue, forKey: "dataBranch") }
    }
}
