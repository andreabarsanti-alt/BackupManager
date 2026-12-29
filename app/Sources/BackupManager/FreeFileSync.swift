import Foundation

/// FreeFileSync jobs that bring a copy in line with its primary. The app never copies or deletes: it writes a
/// .ffs_gui job and opens it in FreeFileSync, which compares the live drives, lists every action and waits for
/// the user to press Synchronize. Each job is limited (include filter) to the files the last scans found:
///   missing  files with no counterpart on the copy; only adds, deletes nothing
///   update   same path, newer on the primary; the copy's old version goes to the Trash
///   moved    same name, size and date in another folder: copied to the primary's place, old place to the Trash
///   keep     only on the copy: copied to the primary; deletes nothing    } the user picks
///   remove   only on the copy: to the Trash of the copy                  } one of the two
///   delete   (Copies, Duplicates) files with enough copies elsewhere: an empty folder on the left, so they go to the Trash

/// Complete lists behind a Comparison (which keeps only examples).
struct SyncLists {
    var missing: [FileEntry] = []
    var moved: [(primary: FileEntry, copyPath: String)] = []
    var different: [(primary: FileEntry, copy: FileEntry)] = []
    var extra: [FileEntry] = []                       // only on the copy
    var copyLibraries: [String: Int] = [:]            // library on the copy → files listed in it
    var copyFiles: [FileEntry] = []                   // every file on the copy
}

struct SyncJob: Encodable {
    struct Place: Encodable { var path: String; var files: Int; var bytes: Int64 }
    var kind: String                  // missing | update | moved | keep | remove
    var title: String
    var intent: String
    var effects: [String]             // what FreeFileSync will do, in plain words
    var warnings: [String] = []
    var files: Int
    var bytes: Int64
    var places: [Place]               // folders concerned, largest first (at most 12)
    var include: [String]             // FreeFileSync filter items (not sent to the page)
    enum CodingKeys: String, CodingKey { case kind, title, intent, effects, warnings, files, bytes, places }
}

enum FreeFileSync {
    static let app = "/Applications/FreeFileSync.app"

    /// A filter item for one path, relative to the volume. Characters FreeFileSync treats specially become "?"
    /// (any one character); `exact` is false then.
    static func item(_ path: String, folder: Bool = false) -> (text: String, exact: Bool) {
        var exact = true
        var chars = path.unicodeScalars.map { u -> Character in
            if "*?|;\\".unicodeScalars.contains(u) || CharacterSet.controlCharacters.contains(u) { exact = false; return "?" }
            return Character(u)
        }
        if let l = chars.last, l.isWhitespace || l == ":" { chars[chars.count - 1] = "?"; exact = false }
        return ("/" + String(chars) + (folder ? "/" : ""), exact)
    }

    /// Of these paths, the ones whose filter item stands for that path only: exact names, and names with special
    /// characters whose "?" matches no other file or folder in `all`. Upper and lower case count as the same, as in
    /// FreeFileSync. For jobs that remove files.
    static func unambiguous(_ paths: [String], among all: [[FileEntry]]) -> Set<String> {
        var good = Set<String>(), check: [(path: String, pattern: [UInt8])] = []
        for p in paths {
            let i = item(p)
            if i.exact { good.insert(p) }
            // A replaced character longer than one byte is not trusted to a single "?".
            else if i.text.utf8.count == p.utf8.count + 1 { check.append((p, Array(i.text.dropFirst().lowercased().utf8))) }
        }
        guard !check.isEmpty else { return good }
        let q = UInt8(ascii: "?")
        // Sorted, so that each pattern looks only at the paths sharing its beginning (up to the first "?").
        let sorted = all.joined().map { (key: Array($0.path.lowercased().utf8), path: $0.path) }.sorted { $0.key.lexicographicallyPrecedes($1.key) }
        for (path, pattern) in check {
            let start = Array(pattern.prefix { $0 != q })
            var lo = 0, hi = sorted.count
            while lo < hi { let m = (lo + hi) / 2; if sorted[m].key.lexicographicallyPrecedes(start) { lo = m + 1 } else { hi = m } }
            var alone = true
            while alone, lo < sorted.count, sorted[lo].key.starts(with: start) {
                let k = sorted[lo].key
                // A match that ends at a "/" is a folder: the filter would take everything in it.
                if k.count == pattern.count || (k.count > pattern.count && k[pattern.count] == UInt8(ascii: "/")),
                   zip(pattern, k).allSatisfy({ $0 == q ? $1 != UInt8(ascii: "/") : $0 == $1 }), sorted[lo].path != path { alone = false }
                lo += 1
            }
            if alone { good.insert(path) }
        }
        return good
    }

    static func library(_ path: String) -> String? {
        let parts = path.split(separator: "/")
        guard let i = parts.dropLast().firstIndex(where: { p in
            p.lastIndex(of: ".").map { Scanner.libraryExtensions.contains(p[p.index(after: $0)...].lowercased()) } ?? false }) else { return nil }
        return parts[0...i].joined(separator: "/")
    }

    /// Whether a delete job may name this file: not inside a library, a name the filter takes exactly, and not hidden
    /// (hidden files usually belong to something else: .git, settings).
    static func deletable(_ p: String) -> Bool {
        library(p) == nil && item(p).exact && !p.split(separator: "/").contains { $0.hasPrefix(".") }
    }

    static func places(_ files: [FileEntry]) -> [SyncJob.Place] {
        var t: [String: (Int, Int64)] = [:]
        for f in files {
            let k = library(f.path) ?? f.path.split(separator: "/").dropLast().prefix(3).joined(separator: "/")
            t[k, default: (0, 0)].0 += 1; t[k, default: (0, 0)].1 += f.size
        }
        return t.map { SyncJob.Place(path: $0.key, files: $0.value.0, bytes: $0.value.1) }.sorted { ($0.bytes, $1.path) > ($1.bytes, $0.path) }.prefix(12).map { $0 }
    }

    static func jobs(primary: [FileEntry], lists: SyncLists) -> [SyncJob] {
        var out: [SyncJob] = []
        if !lists.missing.isEmpty {
            // Libraries as a whole: scans list only their originals, and a library without its database does not open.
            let libs = Set(lists.missing.compactMap { library($0.path) })
            let loose = lists.missing.filter { library($0.path) == nil }
            // A folder whose every file is missing becomes one item; otherwise the files are named one by one.
            func parents(_ p: String) -> [String] {
                let c = p.split(separator: "/").dropLast()
                return c.isEmpty ? [] : (1...c.count).map { c.prefix($0).joined(separator: "/") }
            }
            var total: [String: Int] = [:], miss: [String: Int] = [:]
            for f in primary { for d in parents(f.path) { total[d, default: 0] += 1 } }
            for f in loose { for d in parents(f.path) { miss[d, default: 0] += 1 } }
            var include = Set(libs.map { item($0, folder: true).text })
            for f in loose {
                if let d = parents(f.path).first(where: { miss[$0] == total[$0] }) { include.insert(item(d, folder: true).text) }
                else { include.insert(item(f.path).text) }
            }
            var job = SyncJob(kind: "missing", title: "Copy missing files",
                              intent: "These files are on the primary and nowhere on the copy. This job completes the backup.",
                              effects: ["Copies them to the same folders on the copy.", "Deletes nothing and replaces nothing."],
                              files: lists.missing.count, bytes: lists.missing.reduce(0) { $0 + $1.size },
                              places: places(lists.missing), include: include.sorted())
            if !libs.isEmpty {
                job.warnings.append("\(libs.count) application librar\(libs.count == 1 ? "y is" : "ies are") completed as a whole (database, previews and other files too), so the real size is larger than shown; FreeFileSync gives the exact figure. Close the application that uses \(libs.count == 1 ? "it" : "them") first.")
            }
            out.append(job)
        }
        // FreeFileSync treats dates within 2 s as equal.
        let newer = lists.different.filter { $0.primary.mtime > $0.copy.mtime + 2 }
        let unclear = lists.different.filter { $0.primary.mtime <= $0.copy.mtime + 2 && !($0.primary.size == $0.copy.size && abs($0.primary.mtime - $0.copy.mtime) <= 2) }
        if !newer.isEmpty {
            let files = newer.map(\.primary)
            var job = SyncJob(kind: "update", title: "Update changed files",
                              intent: "These files exist on both drives in the same place, but the primary has a newer version.",
                              effects: ["Replaces the copy's version with the primary's.", "The old versions go to the Trash of the copy."],
                              files: files.count, bytes: files.reduce(0) { $0 + $1.size }, places: places(files),
                              include: files.map { item($0.path).text }.sorted())
            let sameSize = newer.filter { $0.primary.size == $0.copy.size }.count
            if sameSize > 0 { job.warnings.append("\(sameSize) of them have the same size and only a newer date; their content may well be identical.") }
            if !unclear.isEmpty { job.warnings.append("\(unclear.count) more file(s) differ but are not newer on the primary; they are left alone. Look at them yourself.") }
            out.append(job)
        }
        if !lists.moved.isEmpty {
            // Only names the filter cannot confuse with another file, because this job removes files from their old place.
            let clear = unambiguous(lists.moved.flatMap { [$0.primary.path, $0.copyPath] }, among: [primary, lists.copyFiles])
            let pairs = lists.moved.filter { clear.contains($0.primary.path) && clear.contains($0.copyPath) }
            let files = pairs.map(\.primary)
            var job = SyncJob(kind: "moved", title: "Match moved files",
                              intent: "The copy already has these files, in other folders: they were reorganised on the primary. This job gives the copy the same folders. It is tidying, not safety; skip it if you do not mind the difference.",
                              effects: ["Copies each file to the folder it has on the primary.", "The same file in its old folder on the copy goes to the Trash."],
                              files: files.count, bytes: files.reduce(0) { $0 + $1.size }, places: places(files),
                              include: Set(pairs.flatMap { [item($0.primary.path).text, item($0.copyPath).text] }).sorted())
            job.warnings.append("FreeFileSync copies the data again (it cannot recognise the move on a first run), and the Trash frees its space only when you empty it.")
            job.warnings.append("Matched by name, size and date, not by content.")
            if pairs.count < lists.moved.count { job.warnings.append("\(lists.moved.count - pairs.count) file(s) are left out: their names have special characters that FreeFileSync could confuse with other files.") }
            if !pairs.isEmpty { out.append(job) }
        }
        return out + extraJobs(primary: primary, lists: lists)
    }

    /// Files only on the copy: two alternative jobs, to keep them (copy to the primary) or to remove them.
    private static func extraJobs(primary: [FileEntry], lists: SyncLists) -> [SyncJob] {
        guard !lists.extra.isEmpty else { return [] }
        var out: [SyncJob] = []
        let loose = lists.extra.filter { library($0.path) == nil }
        // A library is copied only as a whole and only where the primary has none: adding files to an existing
        // library, behind its database, would damage it.
        let onPrimary = Set(primary.compactMap { library($0.path) })
        var extraIn: [String: Int] = [:]
        for f in lists.extra { if let l = library(f.path) { extraIn[l, default: 0] += 1 } }
        let whole = Set(extraIn.filter { !onPrimary.contains($0.key) && lists.copyLibraries[$0.key] == $0.value }.keys)
        let keep = lists.extra.filter { f in library(f.path).map(whole.contains) ?? true }
        if !keep.isEmpty {
            var job = SyncJob(kind: "keep", title: "Copy them to the primary",
                              intent: "These files are on the copy and nowhere on the primary. Use this job to keep them: afterwards both drives have them.",
                              effects: ["Copies them from the copy to the same folders on the primary.", "Deletes nothing and replaces nothing."],
                              files: keep.count, bytes: keep.reduce(0) { $0 + $1.size }, places: places(keep),
                              include: Set(whole.map { item($0, folder: true).text } + loose.map { item($0.path).text }).sorted())
            if !whole.isEmpty {
                job.warnings.append("\(whole.count) application librar\(whole.count == 1 ? "y is" : "ies are") copied as a whole (database, previews and other files too), so the real size is larger than shown. Close the application that uses \(whole.count == 1 ? "it" : "them") first.")
            }
            let left = lists.extra.count - keep.count
            if left > 0 { job.warnings.append("\(left) file(s) inside application libraries are left out: adding them to a library the primary already has could damage it.") }
            out.append(job)
        }
        // Exact names only and never a folder, because this job deletes.
        let remove = loose.filter { item($0.path).exact }
        if !remove.isEmpty {
            var job = SyncJob(kind: "remove", title: "Remove them from the copy",
                              intent: "These files are on the copy and nowhere on the primary. Use this job if you deleted them from the primary on purpose.",
                              effects: ["Moves them to the Trash of the copy.", "Changes nothing on the primary."],
                              files: remove.count, bytes: remove.reduce(0) { $0 + $1.size }, places: places(remove),
                              include: remove.map { item($0.path).text }.sorted())
            job.warnings.append("The primary does not have these files, so this may be the last copy of them. Check the list first.")
            let left = lists.extra.count - remove.count
            if left > 0 { job.warnings.append("\(left) file(s) inside application libraries or with special characters in their names are left out.") }
            out.append(job)
        }
        return out
    }

    static func xml(_ job: SyncJob, left: String, right: String, batch: Bool = false) -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&apos;")
        }
        let action = ["missing": #"LeftOnly="right" LeftNewer="none" RightNewer="none" RightOnly="none""#,
                      "update": #"LeftOnly="none" LeftNewer="right" RightNewer="none" RightOnly="none""#,
                      "moved": #"LeftOnly="right" LeftNewer="none" RightNewer="none" RightOnly="right""#,
                      "keep": #"LeftOnly="none" LeftNewer="none" RightNewer="none" RightOnly="left""#,
                      "remove": #"LeftOnly="none" LeftNewer="none" RightNewer="none" RightOnly="right""#,
                      "delete": #"LeftOnly="none" LeftNewer="none" RightNewer="none" RightOnly="right""#][job.kind]!
        let junk = ["*/._*", "*/.DS_Store", "*/.fseventsd/", "*/.DocumentRevisions-V100/", "*/.Spotlight-V100/", "*/.TemporaryItems/", "*/.Trashes/"]
        func items(_ l: [String]) -> String { l.map { "            <Item>\(esc($0))</Item>" }.joined(separator: "\n") }
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <FreeFileSync XmlType="\(batch ? "BATCH" : "GUI")" XmlFormat="23">
            <Notes>\(esc("Backup Manager: \(job.title). \(job.intent)"))</Notes>
            <Compare>
                <Variant>TimeAndSize</Variant>
                <Symlinks>Exclude</Symlinks>
                <IgnoreTimeShift/>
            </Compare>
            <Synchronize>
                <Differences \(action)/>
                <DeletionPolicy>RecycleBin</DeletionPolicy>
                <VersioningFolder Style="Replace"/>
            </Synchronize>
            <Filter>
                <Include>
        \(items(job.include))
                </Include>
                <Exclude>
        \(items(junk))
                </Exclude>
                <SizeMin Unit="None">0</SizeMin>
                <SizeMax Unit="None">0</SizeMax>
                <TimeSpan Type="None">0</TimeSpan>
            </Filter>
            <FolderPairs>
                <Pair>
                    <Left>\(esc(left))</Left>
                    <Right>\(esc(right))</Right>
                </Pair>
            </FolderPairs>
            <Errors Ignore="false" Retry="0" Delay="5"/>
            <PostSyncCommand Condition="Completion"/>
            <LogFolder/>
            <EmailNotification Condition="Always"/>
            <GridViewType>Action</GridViewType>
            \(batch ? "<Batch><ProgressDialog Minimized=\"true\" AutoClose=\"true\"/><ErrorDialog>Cancel</ErrorDialog><PostSyncAction>None</PostSyncAction></Batch>" : "")
        </FreeFileSync>

        """
    }
}
