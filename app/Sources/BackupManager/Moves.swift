import Foundation

/// Moving folders from one backup to another (Volume content → Move data). Where everything goes, and how full a drive gets, is the
/// user's choice: the app shows what a draft would do, and refuses only what does not fit. FreeFileSync copies and deletes:
///   1. copy    from the source to every drive of the destination backup (left-only → copy, never replaces)
///   2. check   SHA-256 of the moved files, on the source and on every new copy (read by the app)
///   3. delete  from every drive of the source backup, to the Trash; only when every file of the move is checked on every new copy
/// Data: moves.json, moves/<id>/files.tsv (the files, fixed when the move starts), moves/<id>/<volume>.tsv (what the check read).
/// The draft is not recorded: it lives in the page.

struct MoveRecord: Codable {
    var id: String
    var source: String                // the volume the folders were chosen on
    var sources: [String]             // every drive volume of its backup, `source` first
    var dest: String                  // backup id
    var dests: [String]               // its volumes, primary first
    var folders: [String]             // "" = everything
    var created: String
    var order: Int                    // moves started together: the one to do first has the lowest
    var files: Int
    var bytes: Int64
}

struct MoveWish { var source: String; var dest: String; var folders: [String] }

extension Database {
    private var movesFile: URL { dir.appendingPathComponent("moves.json") }
    private func moveDir(_ id: String) -> URL { dir.appendingPathComponent("moves/\(id)") }

    func moves() -> [MoveRecord] {
        let all = (try? Data(contentsOf: movesFile)).flatMap { try? JSON.decoder.decode([String: MoveRecord].self, from: $0) } ?? [:]
        return all.values.sorted { ($0.created, $0.order, $0.id) < ($1.created, $1.order, $1.id) }
    }
    func move(_ id: String) throws -> MoveRecord {
        guard let m = moves().first(where: { $0.id == id }) else { throw AppError("Unknown move.") }
        return m
    }
    func saveMove(_ m: MoveRecord, _ files: [FileEntry]) throws {
        lock.lock(); defer { lock.unlock() }
        var m = m
        m.files = files.count; m.bytes = files.reduce(0) { $0 + $1.size }
        try FileManager.default.createDirectory(at: moveDir(m.id), withIntermediateDirectories: true)
        try Data(Scanner.lines(files).utf8).write(to: moveDir(m.id).appendingPathComponent("files.tsv"), options: .atomic)
        var all = Dictionary(moves().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        all[m.id] = m
        try writeJSON(all, movesFile)
    }
    func moveFiles(_ id: String) throws -> [FileEntry] {
        guard let t = try? String(contentsOf: moveDir(id).appendingPathComponent("files.tsv"), encoding: .utf8) else { throw AppError("The file list of this move is missing: Sync, or stop following the move and make it again.") }
        return Scanner.parse(t)
    }
    func removeMove(_ id: String) throws {
        lock.lock(); defer { lock.unlock() }
        try writeJSON(Dictionary(moves().filter { $0.id != id }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }), movesFile)
        try? FileManager.default.removeItem(at: moveDir(id))
    }
    /// What the check read on one volume. A file that could not be read has "error: why" instead of a fingerprint.
    func moveSums(_ id: String, _ volume: String) -> [String: ChecksumEntry] { Self.sums(moveDir(id).appendingPathComponent("\(volume).tsv")) }
    func saveMoveSums(_ id: String, _ volume: String, _ e: [String: ChecksumEntry]) throws {
        lock.lock(); defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: moveDir(id).path) else { return }      // the move was removed meanwhile
        try Self.saveSums(e, moveDir(id).appendingPathComponent("\(volume).tsv"))
    }
}

private extension ChecksumEntry {
    var error: String? { sha256.hasPrefix("error: ") ? String(sha256.dropFirst(7)) : nil }
}

/// The same file: size, and date within 2 s (what FreeFileSync takes as equal).
private func same(_ a: FileEntry, _ b: FileEntry) -> Bool { a.size == b.size && abs(a.mtime - b.mtime) <= 2 }
private func onDisk(_ size: Int64) -> Int64 { (size + 4095) / 4096 * 4096 }

struct MovePreview: Encodable {
    struct Drive: Encodable {
        var uuid: String; var label: String
        var free: Int64; var live: Bool; var at: String?      // live: asked now; else when it was read
        var estimated: Bool           // a later scan listed more than was used then: free space worked out from the scan
        var trash: Int64?             // measured now; nil: not known
        var copied: Int64             // free after the copies, nothing deleted yet
        var emptied: Int64            // free after the deletes too, with the Trash emptied
    }
    struct Left: Encodable { var library = Tally(), name = Tally(), conflict = Tally(), twice = Tally(); var examples: [String: [String]] = [:] }
    struct Short: Encodable { var label: String; var need: Int64; var free: Int64 }
    struct Move: Encodable {
        var files = 0; var bytes: Int64 = 0
        var already = Tally()         // of these, on every drive of the destination already
        var left = Left()
        var state = "choose"          // choose (no destination yet) | fits | after | trash | no | error
        var order: Int?               // position in the order that works
        var after: [Int] = []         // moves of this draft that must free space first (their Trash emptied too)
        var short: [Short] = []       // where it does not fit
        var error: String?
    }
    var drives: [Drive]
    var moves: [Move]
}

struct MovesView: Encodable {
    struct Destination: Encodable { var id: String; var name: String; var volumes: [String]; var note: String? }
    struct Place: Encodable {
        var uuid: String; var label: String; var connected: Bool
        var files: Tally              // destination: copied there; source: still there
        var checked: Tally            // read by the check without error
    }
    struct Problem: Encodable { var path: String; var why: String }
    struct Active: Encodable {
        var move: MoveRecord
        var from: [Place], to: [Place]
        var verified: Tally           // the same content on the source and every new copy
        var problems: [Problem]       // first 200
        var problemCount: Int
    }
    var active: [Active]
    var destinations: [Destination]
}

struct TrashSize: Encodable {
    struct Owner: Encodable { var name: String; var mine: Bool; var bytes: Int64; var unreadable: Bool }
    var bytes: Int64
    var unknown: Bool                 // some Trash could not be read
    var owners: [Owner]
}

extension API {
    // MARK: Which volumes

    private func backupVolumes(of volume: String) -> [String] {
        let active = db.activeVolumes()
        guard let b = db.backups().values.first(where: { $0.primary == volume || $0.copies.contains(volume) }) else { return [volume] }
        return [volume] + ([b.primary] + b.copies).filter { $0 != volume && active[$0] != nil }
    }

    /// Why a backup cannot take a move, whatever the space.
    private func destinationNote(_ b: BackupRecord) -> String? {
        let vols = db.activeVolumes(), all = [b.primary] + b.copies
        guard vols[b.primary] != nil, Set(all.compactMap { vols[$0]?.diskId }).count >= 2 else { return "it has no copy on another drive" }
        if let u = all.first(where: { vols[$0] != nil && db.fileListStamp($0) == nil }) { return "scan \(volumeLabel(u)) first" }
        return nil
    }

    private func resolve(_ w: MoveWish) throws -> (sources: [String], dests: [String]) {
        let vols = db.activeVolumes()
        guard vols[w.source] != nil else { throw AppError("Unknown volume: choose the folders again.") }
        guard let b = db.backups()[w.dest] else { throw AppError("Unknown backup: choose the destination again.") }
        if let n = destinationNote(b) { throw AppError("\(b.name) cannot take files: \(n).") }
        let from = backupVolumes(of: w.source), to = ([b.primary] + b.copies).filter { vols[$0] != nil }
        guard Set(from).isDisjoint(with: to) else { throw AppError("The files are already in that backup: choose another one.") }
        for u in from where db.fileListStamp(u) == nil { throw AppError("Scan \(volumeLabel(u)) first.") }
        return (from, to)
    }

    /// Paths of a volume's list without case, as most Mac volumes compare them.
    private func byPath(_ uuid: String) throws -> [String: FileEntry] {
        let stamp = db.fileListStamp(uuid)
        movesLock.lock(); let c = pathIndex[uuid]; movesLock.unlock()
        if let c, c.stamp == stamp { return c.files }
        let d = Dictionary(try tree(uuid).files.map { ($0.path.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        movesLock.lock(); pathIndex[uuid] = (stamp, d); movesLock.unlock()
        return d
    }

    /// The files of the chosen folders that a move can take, and what is left out. `taken`: already in another move.
    private func moveSelection(_ w: MoveWish, sources: [String], dests: [String], taken: Set<String>) throws -> (files: [FileEntry], left: MovePreview.Left) {
        let all = try tree(w.source).files, whole = w.folders.contains("")
        let prefixes = w.folders.map { $0 + "/" }
        let chosen = whole ? all : all.filter { f in prefixes.contains { f.path.hasPrefix($0) } }
        let there = try dests.map(byPath)
        let clear = FreeFileSync.unambiguous(chosen.map(\.path), among: try (sources + dests).map { try tree($0).files })
        var left = MovePreview.Left(), out: [FileEntry] = [], seen = Set<String>()
        func leave(_ kind: String, _ k: WritableKeyPath<MovePreview.Left, Tally>, _ f: FileEntry) {
            left[keyPath: k].add(f.size)
            if left.examples[kind, default: []].count < 100 { left.examples[kind, default: []].append(f.path) }
        }
        for f in chosen {
            let key = f.path.lowercased()
            if taken.contains(f.path) { leave("twice", \.twice, f) }
            else if FreeFileSync.library(f.path) != nil { leave("library", \.library, f) }
            else if !clear.contains(f.path) { leave("name", \.name, f) }
            // Another file at its place (or, on a source that tells upper from lower case, one with the same name).
            else if there.contains(where: { d in d[key].map { !same($0, f) } ?? false }) || !seen.insert(key).inserted { leave("conflict", \.conflict, f) }
            else { out.append(f) }
        }
        return (out, left)
    }

    // MARK: The draft

    private struct Room { var label: String; var free: Int64; var live: Bool; var at: String?; var estimated = false; var container: String?; var disk: String; var apfs: Bool }

    private func rooms() -> [String: Room] {
        let vols = db.activeVolumes(), connected = Hardware.connected(fresh: true).flatMap(\.volumes)
        var out: [String: Room] = [:]
        for v in vols.values {
            let apfs = v.filesystemType == "apfs"
            if let c = connected.first(where: { $0.uuid == v.uuid }) {
                out[v.uuid] = Room(label: volumeLabel(v.uuid), free: c.freeBytes, live: true, container: c.apfsContainer, disk: v.diskId, apfs: apfs)
            } else if let r = db.readings(v.diskId).last(where: { $0.volumes.contains { $0.uuid == v.uuid } }), let q = r.volumes.first(where: { $0.uuid == v.uuid }) {
                var room = Room(label: volumeLabel(v.uuid), free: q.freeBytes, live: false, at: r.readAt, disk: v.diskId, apfs: apfs)
                // Files listed after that reading that were not on the drive then.
                if let s = db.scans(v.uuid).last(where: { $0.status == "complete" }), s.scannedAt > r.readAt, s.bytes > q.usedBytes {
                    room.free = max(0, q.freeBytes - (s.bytes - q.usedBytes)); room.at = s.scannedAt; room.estimated = true
                }
                out[v.uuid] = room
            }
        }
        return out
    }

    /// Use (positive) or free (negative) space on a volume; volumes of one APFS container share theirs. When it is not known
    /// whether two volumes share (not connected), what is used counts for both, what is freed only for the volume itself.
    private func take(_ n: Int64, _ u: String, _ f: inout [String: Int64], _ rooms: [String: Room]) {
        guard let me = rooms[u] else { return }
        f[u, default: 0] -= n
        guard me.apfs else { return }
        for (o, r) in rooms where o != u && r.disk == me.disk && r.apfs {
            if let a = me.container, let b = r.container { if a == b { f[o, default: 0] -= n } } else if n > 0 { f[o, default: 0] -= n }
        }
    }

    /// What a move still uses on each destination volume and frees on each source volume, from the lists.
    private func effect(_ files: [FileEntry], _ sources: [String], _ dests: [String]) throws -> (uses: [String: Int64], frees: [String: Int64], already: Tally) {
        var uses: [String: Int64] = [:], frees: [String: Int64] = [:], already = Tally()
        let to = try dests.map { ($0, try byPath($0)) }, from = try sources.map { ($0, try byPath($0)) }
        for f in files {
            let key = f.path.lowercased()
            var everywhere = true
            for (u, d) in to where d[key].map({ same($0, f) }) != true { uses[u, default: 0] += onDisk(f.size); everywhere = false }
            if everywhere { already.add(f.size) }
            for (u, d) in from where d[key].map({ same($0, f) }) == true { frees[u, default: 0] += onDisk(f.size) }
        }
        return (uses, frees, already)
    }

    private struct Planned { var files: [FileEntry]; var sources: [String]; var dests: [String]; var uses: [String: Int64]; var frees: [String: Int64] }

    /// `trash`: bytes in the Trash of the connected volumes, as measured for the page.
    func movePreview(_ wishes: [MoveWish], trash: [String: Int64]) throws -> MovePreview { try planMoves(wishes, trash: trash).view }

    private func planMoves(_ wishes: [MoveWish], trash: [String: Int64]) throws -> (view: MovePreview, plans: [Planned?]) {
        let rooms = rooms(), start = rooms.mapValues(\.free)
        // `now`: nothing freed. `later`: with what earlier moves of the draft free. `copied`, `emptied`: for the table.
        var now = start, later = start, copied = start, emptied = start, touched: [String] = []
        func touch(_ l: [String]) { for u in l where !touched.contains(u) { touched.append(u) } }
        var taken: [String: Set<String>] = [:]
        // Moves already started come first: their copies still need room, and what they will free is not counted on.
        for m in db.moves() {
            guard let files = try? db.moveFiles(m.id), let e = try? effect(files, m.sources, m.dests) else { continue }
            for u in m.sources { taken[u, default: []].formUnion(files.map(\.path)) }
            for (u, n) in e.uses { take(n, u, &now, rooms); take(n, u, &later, rooms); take(n, u, &copied, rooms); take(n, u, &emptied, rooms) }
            for (u, n) in e.frees { take(-n, u, &emptied, rooms) }
        }
        var views: [MovePreview.Move] = [], plans: [Planned?] = []
        for w in wishes {
            var v = MovePreview.Move(), plan: Planned?
            do {
                let r: (sources: [String], dests: [String]) = w.dest.isEmpty ? (backupVolumes(of: w.source), []) : try resolve(w)
                let s = try moveSelection(w, sources: r.sources, dests: r.dests, taken: taken[w.source] ?? [])
                v.files = s.files.count; v.bytes = s.files.reduce(0) { $0 + $1.size }; v.left = s.left
                for u in r.sources { taken[u, default: []].formUnion(s.files.map(\.path)) }
                if !w.dest.isEmpty {
                    let e = try effect(s.files, r.sources, r.dests)
                    v.already = e.already; v.state = "fits"
                    if s.files.isEmpty { v.state = "error"; v.error = "Nothing to move: every file is left out." }
                    else {
                        plan = Planned(files: s.files, sources: r.sources, dests: r.dests, uses: e.uses, frees: e.frees)
                        touch(r.sources + r.dests)
                        for (u, n) in e.uses { take(n, u, &copied, rooms); take(n, u, &emptied, rooms) }
                        for (u, n) in e.frees { take(-n, u, &emptied, rooms) }
                    }
                }
            } catch { v.state = "error"; v.error = error.localizedDescription }
            views.append(v); plans.append(plan)
        }
        // An order that works: each time the first move that fits, without waiting if one can.
        func short(_ p: Planned, _ free: [String: Int64], _ extra: [String: Int64] = [:]) -> [MovePreview.Short] {
            var t = free
            for (u, n) in p.uses { take(n, u, &t, rooms) }
            return p.uses.keys.sorted().compactMap { u in
                let had = (free[u] ?? 0) + (extra[u] ?? 0), left = (t[u] ?? 0) + (extra[u] ?? 0)
                return left < 0 ? .init(label: rooms[u]?.label ?? volumeLabel(u), need: had - left, free: had) : nil
            }
        }
        var waiting = plans.indices.filter { plans[$0] != nil }, done: [Int] = []
        while !waiting.isEmpty {
            guard let i = waiting.first(where: { short(plans[$0]!, now).isEmpty }) ?? waiting.first(where: { short(plans[$0]!, later).isEmpty })
                    ?? waiting.first(where: { short(plans[$0]!, later, trash).isEmpty }) else { break }
            let p = plans[i]!, tight = short(p, now)
            if !tight.isEmpty {
                views[i].short = tight
                if short(p, later).isEmpty {
                    views[i].state = "after"
                    views[i].after = done.filter { j in !Set(plans[j]!.frees.keys).isDisjoint(with: p.uses.keys) }
                } else { views[i].state = "trash"; views[i].short = short(p, later) }
            }
            views[i].order = done.count
            for (u, n) in p.uses { take(n, u, &now, rooms); take(n, u, &later, rooms) }
            for (u, n) in p.frees { take(-n, u, &later, rooms) }
            done.append(i); waiting.removeAll { $0 == i }
        }
        for i in waiting { views[i].state = "no"; views[i].short = short(plans[i]!, later, trash) }
        let drives = touched.compactMap { u in rooms[u].map { r in
            MovePreview.Drive(uuid: u, label: r.label, free: r.free, live: r.live, at: r.at, estimated: r.estimated, trash: trash[u],
                              copied: copied[u] ?? r.free, emptied: (emptied[u] ?? r.free) + (trash[u] ?? 0))
        } }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        return (MovePreview(drives: drives, moves: views), plans)
    }

    /// Record the moves of a draft with their files. Nothing is copied yet.
    func startMoves(_ wishes: [MoveWish], trash: [String: Int64]) throws {
        db.lock.lock(); defer { db.lock.unlock() }
        guard !wishes.isEmpty else { throw AppError("The draft is empty.") }
        let (view, plans) = try planMoves(wishes, trash: trash)
        for (i, v) in view.moves.enumerated() {
            if v.state == "choose" { throw AppError("Choose a destination for move \(i + 1).") }
            if v.state == "error" { throw AppError("Move \(i + 1): \(v.error ?? "it cannot be done.")") }
            if v.state == "no" { throw AppError("Move \(i + 1) does not fit on \(v.short.map(\.label).joined(separator: " and ")).") }
        }
        let now = isoNow()
        for (i, p) in plans.enumerated() {
            guard let p else { continue }
            try db.saveMove(MoveRecord(id: UUID().uuidString, source: wishes[i].source, sources: p.sources, dest: wishes[i].dest, dests: p.dests,
                                       folders: wishes[i].folders.sorted(), created: now, order: view.moves[i].order ?? i, files: 0, bytes: 0), p.files)
        }
        git.commitData("Start \(wishes.count) move\(wishes.count == 1 ? "" : "s"): " + wishes.map { "\(volumeLabel($0.source)) → \(db.backups()[$0.dest]?.name ?? "?")" }.joined(separator: ", "))
    }

    // MARK: Moves under way

    /// Where each file of a move stands, from the lists and the check.
    private func standing(_ m: MoveRecord, _ files: [FileEntry]) throws -> (verified: Set<String>, problems: [MovesView.Problem]) {
        let src = db.moveSums(m.id, m.source), from = try? byPath(m.source)
        let to = m.dests.map { (label: volumeLabel($0), sums: db.moveSums(m.id, $0), files: (try? byPath($0)) ?? [:]) }
        var ok = Set<String>(), bad: [MovesView.Problem] = []
        for f in files {
            let key = f.path.lowercased()
            func fits(_ e: ChecksumEntry?) -> ChecksumEntry? { e.flatMap { same(FileEntry(path: f.path, size: $0.size, mtime: $0.mtime), f) ? $0 : nil } }
            let s = fits(src[f.path])
            var why: String?, all = s != nil && s?.error == nil
            if let e = s?.error { why = "on \(volumeLabel(m.source)): \(e)" }
            else if s == nil, from?[key].map({ same($0, f) }) != true { why = "no longer on \(volumeLabel(m.source)) as when the move started" }
            for d in to {
                let e = fits(d.sums[f.path])
                if let s, let e, s.error == nil, e.sha256 == s.sha256 { continue }
                all = false
                if let g = d.files[key], !same(g, f) { why = why ?? "another file has its place on \(d.label)" }
                else if let x = e?.error { why = why ?? "on \(d.label): \(x)" }
                else if e != nil, s != nil, s?.error == nil { why = why ?? "its content on \(d.label) is not the same as on \(volumeLabel(m.source)). Compare the two; if the one on \(d.label) is wrong, move it to the Trash there, press Look again, then copy and check again" }
            }
            if all { ok.insert(f.path) } else if let why { bad.append(.init(path: f.path, why: why)) }
        }
        return (ok, bad)
    }

    func movesView() throws -> MovesView {
        let mounted = Set(Hardware.connected().flatMap(\.volumes).map(\.uuid))
        let active = try db.moves().map { m -> MovesView.Active in
            let files = try db.moveFiles(m.id), st = try standing(m, files)
            func place(_ u: String) -> MovesView.Place {
                let list = (try? byPath(u)) ?? [:], sums = db.moveSums(m.id, u)
                var p = MovesView.Place(uuid: u, label: volumeLabel(u), connected: mounted.contains(u), files: Tally(), checked: Tally())
                for f in files {
                    if list[f.path.lowercased()].map({ same($0, f) }) == true { p.files.add(f.size) }
                    if let e = sums[f.path], e.error == nil { p.checked.add(f.size) }
                }
                return p
            }
            var ok = Tally()
            for f in files where st.verified.contains(f.path) { ok.add(f.size) }
            return .init(move: m, from: m.sources.map(place), to: m.dests.map(place), verified: ok,
                         problems: Array(st.problems.prefix(200)), problemCount: st.problems.count)
        }
        let dest = db.backups().values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { MovesView.Destination(id: $0.id, name: $0.name, volumes: [$0.primary] + $0.copies, note: destinationNote($0)) }
        return MovesView(active: active, destinations: dest)
    }

    /// What is at a path now, as a scan would list it. Nil: nothing there.
    private func fileNow(_ root: String, _ path: String) -> (entry: FileEntry, device: dev_t)? {
        var s = stat()
        guard lstat(root + "/" + path, &s) == 0 else { return nil }
        // Something that is not a file: never equal to one.
        let size = s.st_mode & S_IFMT == S_IFREG ? Int64(s.st_size) : -1
        return (FileEntry(path: path, size: size, mtime: Int64(Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9)), s.st_dev)
    }

    /// Look at the moves' files on the connected drives; the lists follow what changed. Returns how many paths had changed.
    func lookAtMoves() throws -> Int {
        let mounts = Dictionary(Hardware.connected(fresh: true).flatMap(\.volumes).map { ($0.uuid, $0.mount) }, uniquingKeysWith: { a, _ in a })
        let scanning = scanningVolumes()
        var changed = Set<String>()
        for m in db.moves() {
            let files = try db.moveFiles(m.id)
            for u in m.sources + m.dests where !scanning.contains(u) {
                guard let root = mounts[u], let list = try? byPath(u) else { continue }
                for f in files {
                    let was = list[f.path.lowercased()], now = fileNow(root, f.path)?.entry
                    if was?.size != now?.size || was?.mtime != now?.mtime { changed.insert(root + "/" + f.path) }
                }
            }
        }
        if !changed.isEmpty { _ = try recheck(Array(changed), by: "a move") }
        return changed.count
    }

    /// Write a move's job for one of its volumes and open it: the copy to a destination, or the delete from a source.
    /// `left`: files not in the job because they, or what is at their place, are not as expected.
    func openMoveJob(_ id: String, volume: String, reveal: Bool) throws -> (files: Int, left: Int) {
        let m = try db.move(id), files = try db.moveFiles(id), label = volumeLabel(volume)
        let connected = Hardware.connected(fresh: true).flatMap(\.volumes)
        func mount(_ u: String) throws -> String {
            guard let v = connected.first(where: { $0.uuid == u }) else { throw AppError("Connect \(volumeLabel(u)) first.") }
            return v.mount
        }
        var todo: [FileEntry] = [], left = 0
        if m.dests.contains(volume) {
            let from = try mount(m.source), to = try mount(volume)
            for f in files {
                if let g = fileNow(to, f.path) { if !same(g.entry, f) { left += 1 }; continue }
                guard let s = fileNow(from, f.path), same(s.entry, f) else { left += 1; continue }
                todo.append(f)
            }
            guard !todo.isEmpty else { throw AppError(left > 0 ? "Nothing to copy: \(left) files are not as when the move started. See the list of problems." : "Everything is on \(label) already.") }
            let need = todo.reduce(0) { $0 + onDisk($1.size) }, free = connected.first { $0.uuid == volume }?.freeBytes ?? 0
            guard need <= free else {
                throw AppError("It does not fit yet: \(gb(need)) to copy, \(gb(free)) free on \(label). Files in its Trash still take space until you empty it.")
            }
            let job = SyncJob(kind: "missing", title: "Move, copy to \(label)", intent: "\(todo.count) files to move from \(volumeLabel(m.source)). This job only copies them: nothing is deleted or replaced.",
                              effects: [], files: todo.count, bytes: todo.reduce(0) { $0 + $1.size }, places: [], include: todo.map { FreeFileSync.item($0.path).text }.sorted())
            // Copied anew: what an earlier check read there no longer says anything.
            var sums = db.moveSums(id, volume); let before = sums.count
            for f in todo { sums[f.path] = nil }
            if sums.count != before { try db.saveMoveSums(id, volume, sums); git.commitData("Move: \(before - sums.count) files to copy to \(label) again") }
            try openJob(job, left: from, right: to, name: "Move \(volumeLabel(m.source)) to \(label) - copy", reveal: reveal)
            return (todo.count, left)
        }
        guard m.sources.contains(volume) else { throw AppError("That drive is not part of this move.") }
        let st = try standing(m, files)
        guard st.verified.count == files.count else { throw AppError("Not yet: \(files.count - st.verified.count) of \(files.count) files are not checked on every new copy.") }
        // Every new copy is looked at once more, so they must all be here.
        let root = try mount(volume), copies = try m.dests.map(mount)
        for f in files {
            guard let here = fileNow(root, f.path) else { continue }            // gone already
            guard same(here.entry, f), copies.allSatisfy({ c in fileNow(c, f.path).map { same($0.entry, f) && $0.device != here.device } ?? false }) else { left += 1; continue }
            todo.append(f)
        }
        guard !todo.isEmpty else { throw AppError(left > 0 ? "Nothing to delete: \(left) files, or their new copies, are not as they were checked." : "Nothing of this move is on \(label) any more.") }
        let job = SyncJob(kind: "delete", title: "Move, delete from \(label)", intent: "\(todo.count) files moved to \(m.dests.map(volumeLabel).joined(separator: " and ")), where their content was checked. Review the list, then Synchronize: they go to the Trash.",
                          effects: [], files: todo.count, bytes: todo.reduce(0) { $0 + $1.size }, places: [], include: todo.map { FreeFileSync.item($0.path).text }.sorted())
        _ = try writeDeleteJob(job, root: root, name: "Move - delete from \(label)", reveal: reveal)
        return (todo.count, left)
    }

    private func gb(_ n: Int64) -> String { n < 1_000_000_000 ? "\(n / 1_000_000) MB" : String(format: "%.1f GB", Double(n) / 1e9) }

    /// Leave out of a move the files with a problem: they stay where they are.
    func dropMoveProblems(_ id: String) throws -> Int {
        db.lock.lock(); defer { db.lock.unlock() }
        let m = try db.move(id), files = try db.moveFiles(id), bad = Set(try standing(m, files).problems.map(\.path))
        guard !bad.isEmpty else { return 0 }
        try db.saveMove(m, files.filter { !bad.contains($0.path) })
        git.commitData("Move from \(volumeLabel(m.source)): \(bad.count) files left out")
        return bad.count
    }

    /// Finished, or no longer wanted: the app forgets the move, files stay where they are. Fingerprints go on with volumes that have them.
    func endMove(_ id: String) throws {
        db.lock.lock(); defer { db.lock.unlock() }
        let m = try db.move(id)
        if movesBusy(id) { throw AppError("Its files are being checked: pause that first.") }
        for d in m.dests where db.hasChecksums(d) {
            var all = db.checksums(d)
            for (p, e) in db.moveSums(id, d) where e.error == nil && all[p] == nil { all[p] = e }
            try db.saveChecksums(d, all)
        }
        try db.removeMove(id)
        git.commitData("End of the move \(volumeLabel(m.source)) → \(db.backups()[m.dest]?.name ?? "?")")
    }

    /// The Trash of each connected volume, by account. Reads names and sizes only.
    func trashSizes() -> [String: TrashSize] {
        var out: [String: TrashSize] = [:]
        for v in Hardware.connected().flatMap(\.volumes) where db.activeVolumes()[v.uuid] != nil {
            let l = Space.measure(v.mount, [".Trashes"], shouldStop: { false }, progress: { _, _ in }) ?? []
            let owners = l.map { p -> TrashSize.Owner in
                let id = UInt32((p.name as NSString).lastPathComponent)
                return .init(name: id.flatMap { getpwuid($0) }.map { String(cString: $0.pointee.pw_name) } ?? "account \(id.map(String.init) ?? "?")",
                             mine: id == getuid(), bytes: p.bytes, unreadable: p.unreadable > 0)
            }
            out[v.uuid] = TrashSize(bytes: owners.reduce(0) { $0 + $1.bytes }, unknown: owners.contains(where: \.unreadable), owners: owners)
        }
        return out
    }

    // MARK: The check

    /// SHA-256 of a move's files on one volume; those already read without a problem are skipped, so it also resumes.
    func startMoveCheck(_ id: String, volume: String) throws {
        let m = try db.move(id), files = try db.moveFiles(id)
        guard volume == m.source || m.dests.contains(volume), let v = db.volumes()[volume] else { throw AppError("That drive is not part of this check.") }
        let (root, device) = try beginMoveCheck(id, v)
        DispatchQueue.global(qos: .utility).async {
            let source = volume == m.source ? [:] : self.db.moveSums(id, m.source)
            let baseline = volume == m.source ? self.db.checksums(volume) : [:]        // fingerprints from earlier runs in Health
            var sums = self.db.moveSums(id, volume), saved = Date(), told = Date.distantPast, problem: String?
            let todo = files.filter { f in
                guard let e = sums[f.path], e.error == nil, same(FileEntry(path: f.path, size: e.size, mtime: e.mtime), f) else { return true }
                return source[f.path].map { $0.error == nil && $0.sha256 != e.sha256 } ?? false      // not the same last time: read again
            }
            let total = todo.reduce(Int64(0)) { $0 + $1.size }
            var bytes: Int64 = 0, n = 0, absent = 0
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: Checksummer.chunk, alignment: 4096)
            defer { buffer.deallocate() }
            func here() -> Bool { FileManager.default.fileExists(atPath: root) && access("/dev/" + device, F_OK) == 0 }
            func tell() { told = Date(); self.moveCheckProgress(v.diskId, total > 0 ? Double(bytes) / Double(total) : 0, "\(n) of \(todo.count) files") }
            for f in todo {
                if self.moveCheckStopped(v.diskId) { break }
                guard here() else { problem = "\(self.volumeLabel(volume)) was disconnected during the check: connect it and check again to go on."; break }
                n += 1
                guard let now = self.fileNow(root, f.path), same(now.entry, f) else { absent += 1; sums[f.path] = nil; bytes += f.size; continue }
                var e = ChecksumEntry(path: f.path, size: now.entry.size, mtime: now.entry.mtime, sha256: "", checked: Int64(Date().timeIntervalSince1970))
                do {
                    Self.forgetCached(root + "/" + f.path)
                    guard let sha = try Checksummer.sha256(root + "/" + f.path, buffer: buffer, shouldStop: { self.moveCheckStopped(v.diskId) },
                                                          progress: { k in bytes += Int64(k); if Date().timeIntervalSince(told) > 1 { tell() } }) else { break }
                    e.sha256 = sha
                    if let old = baseline[f.path], old.size == e.size, old.mtime == e.mtime, old.sha256 != sha { e.sha256 = "error: its content changed since its checksum in Health, with the same date" }
                } catch {
                    guard here(), (error as? ReadError)?.isDisconnect != true else { problem = "\(self.volumeLabel(volume)) was disconnected during the check: connect it and check again to go on."; break }
                    e.sha256 = "error: " + error.localizedDescription
                }
                sums[f.path] = e
                if Date().timeIntervalSince(saved) > 60 { try? self.db.saveMoveSums(id, volume, sums); saved = Date() }
            }
            do { try self.db.saveMoveSums(id, volume, sums) } catch { problem = "The check of \(self.volumeLabel(volume)) could not be saved: \(error.localizedDescription)" }
            if problem == nil, absent > 0 { problem = "\(absent) files of the move are not on \(self.volumeLabel(volume)) as expected, so they were not checked." }
            self.git.commitData("Move check of \(self.volumeLabel(volume)): \(n) files read")
            self.endMoveCheck(v.diskId, problem)
        }
    }

    /// Drop what macOS keeps of a file in memory, so that the drive itself is read: the file may just have been copied.
    private static func forgetCached(_ path: String) {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_size > 0, let p = mmap(nil, Int(s.st_size), PROT_READ, MAP_SHARED, fd, 0), p != MAP_FAILED else { return }
        msync(p, Int(s.st_size), MS_INVALIDATE)
        munmap(p, Int(s.st_size))
    }

    // MARK: Requests

    func handleMoves(_ method: String, _ r: [String], _ body: [String: Any]) throws -> String {
        func wishes() throws -> [MoveWish] {
            try (body["moves"] as? [[String: Any]] ?? []).map { w in
                guard let s = w["source"] as? String, let f = w["folders"] as? [String], !f.isEmpty else { throw AppError("Choose folders first.") }
                return MoveWish(source: s, dest: w["dest"] as? String ?? "", folders: f)
            }
        }
        let trash = (body["trash"] as? [String: Any] ?? [:]).compactMapValues { ($0 as? NSNumber)?.int64Value }
        let reveal = body["reveal"] as? Bool ?? false, volume = body["volume"] as? String ?? ""
        switch (method, r.count, r.last ?? "") {
        case ("GET", 1, _): return try JSON.string(movesView())
        case ("GET", 2, "trash"): return try JSON.string(trashSizes())
        case ("POST", 1, _): try startMoves(try wishes(), trash: trash)
        case ("POST", 2, "preview"): return try JSON.string(movePreview(try wishes(), trash: trash))
        case ("POST", 2, "look"): return try JSON.string(["changed": try lookAtMoves()])
        case ("POST", 3, "job"):
            let j = try openMoveJob(r[1], volume: volume, reveal: reveal)
            return try JSON.string(["files": j.files, "left": j.left])
        case ("POST", 3, "check"): try startMoveCheck(r[1], volume: volume)
        case ("POST", 3, "pause"): stopMoveCheck(volume)
        case ("POST", 3, "drop"): return try JSON.string(["left": try dropMoveProblems(r[1])])
        case ("DELETE", 2, _): try endMove(r[1])
        default: throw AppError("Unknown request \(method) \(r.joined(separator: "/"))")
        }
        return try JSON.string(["ok": true])
    }
}
