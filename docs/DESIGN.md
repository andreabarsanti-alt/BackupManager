# Backup Manager — Design

Status: living document. Last updated 25 November 2026.
The earlier, larger design (backups, file lists, checksums, archive, advice) is in git under the
tag `v0-legacy`. This version has six tabs: **Drives**, **Health**, **Backups** (a primary volume and its copies, compared file by
file), **Volume content**, **Mac folders** (folders on a Mac that need backing up) and **Super drive**
(every scanned volume and Mac folder merged into one tree).

## 1. Purpose

Keep a reliable record of every backup drive: what hardware it is, which volumes it holds, how
full it is and how healthy it looks, over the years. Later tabs (file lists, copies, checksums)
build on the same database.

## 2. Principles

| Decision | Meaning |
|---|---|
| **Database first, app as front end** | Everything recorded lives in `data/`. The app reads drives, writes the database and shows it; it keeps nothing of its own. |
| **The database is text, in git** | JSON and JSON Lines, sorted keys, so git stores and shows only what changed. Chosen over SQLite because file lists and checksums are coming: a SQLite file is a new binary blob at every commit, text files diff line by line. If fast queries are ever needed, a SQLite index can be built from `data/` locally (not in git). |
| **Drives = hardware, for now** | No folders, files or backup sets on this tab. |
| **Read collects, checks are started by the user** | Read records only what macOS already knows (plus SMART and the system log). Filesystem check, speed test and surface read run only when started from the Health tab. |
| **Only the app acts on the drives, read-only** | Reading uses diskutil and the macOS hardware registry; no file on a drive is opened, nothing is written. Claude never touches the drives; it may read `data/`. |
| **App collects, Claude analyses, the user acts** | As before: the app is the reproducible collector, Claude is the analyst, real actions are the user's. |
| **Space is information, not health** | Fullness is shown, but does not make a drive unhealthy. |
| **Files, not photos** | Content is file names, sizes and modification dates (checksums later). No EXIF or other content metadata. |
| **Libraries: only the originals** | Inside application libraries only the originals are listed: `originals/` or `Masters/` (Photos, iPhoto, Aperture, Lightroom CC) and `Original Media/` (Final Cut, iMovie). Thumbnails, previews, caches and databases are skipped without being walked and counted as "library items that are not originals"; Lightroom previews (`.lrdata`) are skipped whole. (Chosen because walking whole libraries on hard drives took very long, and the originals are what matters.) |
| **Hidden and system files are counted, not listed** | System folders at the root (`.Spotlight-V100`, `.fseventsd`, `.Trashes`, `$RECYCLE.BIN`, …) and hidden folders (`.git`, …) count as one item each and are not walked; `.DS_Store`, `._*`, other dot-files and symbolic links are counted per file. |
| **Scans are started by the user** | From the Volume content tab; Read stays hardware only. |
| **PHOTOS first** | Top-level folders in `data/settings.json` `show_first` (default `["PHOTOS"]`) are listed first, the rest by size. |
| **Start empty** | Earlier recorded data was not migrated; drives are read again as they are connected. |

Repositories: this one holds the code and the releases (tags `v1.2.3`) on `main`. The data is in the private
**AppData** repository (one data repository for all apps, one branch per app), branch `backupmanager`, which
holds only `data/`. The app's data folder is a checkout of that branch (on this Mac
`/Users/Shared/BackupManagerData`); every change is committed there and **Sync** pulls and pushes it.

## 3. Architecture

```
Backup Manager.app
  AppKit window ── WKWebView ── visualizer/index.html (UI)
        │  window.webkit.messageHandlers.api (method, path, body) → JSON
        ▼
  API.swift ──► Database.swift ──► data/ (text files, git)
     │     └──► Git.swift (commit after each change, sync = pull + push), Merge.swift (Merge… / Use GitHub's Data…)
     └──► Hardware.swift + Connection.swift (diskutil, IORegistry)
```

Swift Package in `app/`, macOS 13+, no dependencies.

**Shared by the accounts of a Mac:** the data folder can be `/Users/Shared/BackupManagerData`. Its owner's app sets
group `staff`, group write and `core.sharedRepository=group`; the app's umask is 002; git gets
`-c safe.directory=<folder>` because the folder may belong to another account. `DataLock` (a lock in the process plus
`flock` on `.git/backupmanager.lock`) lets one writer in at a time across accounts, including commits and Sync. A new
account uses the shared folder at first launch. History files are only ever appended to, never recreated.

## 4. Data model

A **disk** is a physical drive. A **volume** is a mounted file system on it; a disk can hold
several. A **reading** is what was observed when the user pressed Read.

### data/disks.json — `{ "<disk id>": DiskRecord }`

| Field | Source | Meaning |
|---|---|---|
| `id` | app | Fixed at first sight: `SN-<disk serial>`, else `USB-<enclosure serial>`, else `VOL-<first volume UUID>` |
| `label`, `location`, `purchase_date`, `notes`, `symptoms` [{date, text}] | user | `label` is the disk's own label (e.g. written on it), editable; first set from its volume names, never changed by a read |
| `model`, `vendor`, `firmware`, `serial`, `identity_source` | IORegistry, or SMART | The disk's own identity. Empty when a USB enclosure answers with its own name instead (`identity_source` null); filled from SMART when smartmontools gets through |
| `enclosure` {vendor, product, serial, serial_text, firmware} | IORegistry USB device | The USB enclosure / bridge. `serial_text` decodes serials written as hex text (WD) |
| `size_bytes`, `block_size` | diskutil | Physical size |
| `solid_state`, `medium_type` | diskutil, IORegistry | HDD or SSD |
| `partition_scheme` | diskutil | e.g. GUID_partition_scheme |
| `first_seen`, `last_read` | app | |

A connected disk is matched to a record by disk serial, else by any of its volume UUIDs, else
(no disk serial on either side) by enclosure serial and size.

### data/volumes.json — `{ "<volume UUID>": VolumeRecord }`

`uuid`, `disk_id`, `name`, `filesystem` (e.g. "Journaled HFS+"), `filesystem_type` (e.g. hfs),
`case_sensitive`, `journaled`, `encrypted`, `size_bytes`, `first_seen`, `last_read`.
APFS volumes are traced through their container to the physical disk.

### data/readings/<disk id>.jsonl — one line per reading, append-only

`read_at`, `device` (e.g. disk4), `bus_protocol`, `smart_status`,
`io` {read/write errors and retries, bytes, operations, read time and latency in ns — counted by macOS
since the disk was connected}, `smart` (smartmontools, optional), `log` {since, count, lines: kernel
I/O-error messages for this disk since it was mounted, at most 24 h, not before the previous reading},
`connection` {link speed, USB version, hubs, below_capability, summary}, `changes` [hardware or volume
changes since the previous reading], `volumes` [{uuid, name, mount, device, mounted_at, total/used/free bytes}].

### data/checks/<disk id>.jsonl — one line per check the user started

`type` (fsck | speed | surface), `started_at`, `finished_at`, `status`, `summary`, `device`, and per type:
`output` (diskutil verifyVolume report), `speed` {zones: MB/s at 0/25/50/75/95 %, random 4 KiB ms avg/p90},
`surface` {bytes done/size, unreadable 1 MiB regions, slow chunks, MB/s per 1 % zone, status}.

### data/files/<volume UUID>.tsv — the volume's content

`path ⇥ size ⇥ mtime`, one line per file, header line first, sorted by path (UTF-8 byte order), paths in
Unicode NFC (same name on HFS+, APFS and exFAT), tab/newline/backslash escaped as `\t` `\n` `\\`.
Rewritten at every complete scan, so git history shows exactly which files were added, removed or changed.
Over 50 MB it is split into `data/files/<volume UUID>/<top-level folder>.tsv` (GitHub refuses files over 100 MB).
Folders are not stored: the app builds the tree from the paths.

### data/scans/<volume UUID>.jsonl — one line per scan

`scanned_at`, `duration_s`, `status` (complete | stopped | failed), `device`, `mount`, `volume_name`,
`files`, `bytes`, `folders`, `by_kind` {kind: {files, bytes}}, `skipped` {system, ds_store, apple_double,
other_hidden, links, library_other: {files, bytes}}, `errors` (unreadable folders), `added` / `removed` / `modified`
{files, bytes, examples (≤ 200 paths)} versus the previous list. A stopped scan keeps the previous list.

### data/backups.json — `{ "<primary volume UUID>": BackupRecord }`

`id` (= primary UUID), `name`, `primary`, `copies` [volume UUIDs], `created`. A volume belongs to one backup
at most. The app suggests pairs among volumes in no backup: by name (the copy's name is the primary's plus a
marker such as BCKP, BCKUP, BACKUP, COPY, B, 2), else by content (≥ 50 % of the smaller volume's files have
the same path and size on the other); the user confirms.

### data/folders.json — `{ "MAC-<UUID>": FolderRecord }`

Folders on a Mac that should be backed up: `id`, `name`, `path` (absolute), `machine` (the Mac's name),
`machine_id` (hardware UUID, reference only), `user` (account), `added`. In git, so every account and Mac
sharing the data sees them; a folder is scanned only from its own Mac and account.

**The Mac's name** identifies the Mac: a folder is "on this Mac" when its `machine` equals this Mac's name.
The user chooses the name (asked at first launch, prefilled with the computer name; menu **This Mac's
Name…**). It is stored outside the data, in `/Users/Shared/.machine-name` (one line, mode 664), shared by
every app and account on the Mac and never synced. Renaming updates this Mac's folders. Folders whose
`machine_id` is this Mac's hardware UUID take its name (this adopts folders recorded before names
existed). A replacement Mac may take an old Mac's name and with it its folders. Content as for volumes:
`data/files/MAC-<UUID>.tsv`, `data/scans/MAC-<UUID>.jsonl`. Removing a folder from the list deletes the
entry and its file list (git keeps the history); the folder itself is never touched.

A Mac folder's file is *backed up* when a drive volume holds a file with the same name, in a folder with
the same name, same size and date. The Mac folder's own name is the parent of its top-level files, so a
folder `Trip` matches `PHOTOS/Trip/…` on a drive. A file with no such copy but with the same name, size and date in a
folder with another name on a drive is *in a different folder*: shown apart (with where it is), not counted as backed
up. A renamed file is never a copy. Only the Mac folders' own keys are looked up in other folders, so this index stays
small. A folder's page writes a FreeFileSync job (`~/Library/Application Support/BackupManager/freefilesync/`)
that copies its files with no copy (optionally also those in a different folder) to `/Volumes/NEW DRIVE/<folder name>`,
a placeholder: the user picks the drive in FreeFileSync. Built like a backup's "missing" job (only adds; a folder
whose files are all missing is one filter item). In the Super drive a Mac folder appears under its name,
and the Mac counts as one drive.

### data/checksums/<volume UUID>.tsv — content fingerprints

`path ⇥ size ⇥ mtime ⇥ sha256 ⇥ checked`, sorted by path. Started per volume from Health; covers the files of
the volume's last scan, read with the cache bypassed. First run: baseline. Later runs: same size and date but a
different SHA-256 → *changed silently* (reported, old fingerprint kept, drive At risk); new size or date → new
fingerprint (an edit). A file that fails because the drive vanished (ENXIO/ENODEV, or the device is gone) stops the run as
*interrupted* (the drive was disconnected) instead of counting as unreadable, and is read again on resume.
While checksums, surface reads, scans or other checks run, the app keeps the Mac from idle sleep. When a run is
interrupted, the kernel's recent disk/USB messages are saved with it ("Why it stopped") and a read error before
the disconnect marks the drive Watch. Calls to diskutil give up after 10 s, so a drive that dropped off uncleanly
cannot freeze the app (shown as "macOS is not answering about …"). Resumable: the file is rewritten every minute; the position is kept in
`~/Library/Application Support/BackupManager/jobs/<volume>-checksum.json`; quitting the app pauses it. Each run or
pause is a `checksum` line in `data/checks/<disk id>.jsonl`. Backups: identical files whose fingerprints match on
both volumes are *verified*; different fingerprints are flagged.

### data/layout.json — your Super drive folders

`folders` (your folders, also empty ones) and `placements` [{id, source (physical folder path, Mac folders start
with their name), volume (optional: only that volume), target (one of your folders), merge}]. A file goes to the
most specific placement of its folder: `target/<folder name>/…`, or `target/…` when merged. With placements,
anything not placed is under `Unsorted/<physical path>`. Loose files at the top of a volume
are placed with `source: ""` and that volume (shown as a folder named "Loose files", the same for every drive,
so the loose files of a primary and its copy placed in the same folder stay copies). In the app, folders open
in place (▾), so Unsorted and your folders can be seen and dragged between on one screen. Copies are counted on these layout paths (same file name,
folder name, size, date), so merging a copy's folder into the primary's place makes them copies. A view only:
nothing on the drives changes.

## 6. Backups and Super drive

**Comparing a copy with its primary** (from the last complete scans): files with the same path are
*identical* (same size and date) or *different*; the rest are *missing on the copy* or *only on the copy*,
except pairs with the same name, size and date in different folders, which are *moved*. Shown per top-level
folder. Verdict: missing files → Incomplete; different or moved → Watch; otherwise Identical (extra files on
the copy are mentioned). A warning appears when the two scans are more than 30 days apart.

**FreeFileSync jobs** (`FreeFileSync.swift`, shown below a copy's comparison): up to three `.ffs_gui` jobs, each
limited by its include filter to the files found by the last scans. *missing*: left-only → copy, nothing else
(application libraries with missing files are included whole, since scans list only their originals); *update*:
left newer → replace, old version to the Trash; *moved*: the primary's path is copied and the old path on the copy
goes to the Trash (exact names only). The volumes are found by UUID and the job uses their current mount points, so
both must be connected. The app never copies or deletes: it opens the job and the user presses Synchronize.

**Super drive**: every scanned volume merged into one tree by path. For each file: the volumes holding it
(versions that differ in size or date are flagged) and its *copies*: the number of different physical
drives holding a file with the same name, size and date, in a folder with the same name (the rest of
the path may differ, e.g. PHOTOS/2019/a.jpg and Backup/2019/a.jpg). Duplicates on the same drive
(same or another volume of it) are ignored entirely: not counted, not listed. Files with only one copy anywhere are
highlighted, per folder.

**Copies tab** (`Copies.swift`): each file once (the entry with the first of its copies' paths), by number of copies:
1, 2, more than 2, with where they are, by folder, and the files. For files on 3+ drives, a backup is *complete* for
a file when its primary and every copy hold it. With a complete backup: copies in Mac folders can be deleted from the
Mac (*mac*), copies on drives outside every complete backup can be deleted there (*extra*); with two or more complete
backups the user chooses one to delete them from (*backup*, one job per volume of that backup). With none, nothing is
suggested. Each target is a FreeFileSync *delete* job: left = an empty folder
(`~/Library/Application Support/BackupManager/freefilesync/Empty (keep empty)`, refused if not empty), right = the
volume's mount or the Mac folder, include filter = each file by name (never a folder, so files added since the scan
are not touched), right-only → delete to the Trash. Files inside libraries and names that cannot be filtered exactly
are left out. Matched by name, size and date; the user reviews in FreeFileSync and presses Synchronize.

### Files changed by another app — `POST /api/files/recheck {by, paths}`

PhotoCatalog keeps no file lists of its own: it reads these. When it moves, copies or changes files it names their
absolute paths here (from the command line: `--api /api/files/recheck --post-file <json>`), and the lists follow without a
scan (`Recheck.swift`). Each path is looked at, never taken on trust: a file that is there is added or updated, one that is
gone is removed, by the same rules as a scan. Answer: `added`, `removed`, `modified`, `same`, `outside` (in no scanned
drive or folder) and `not_done`: paths that can't be seen now (drive not connected, or another drive with its name;
another Mac's folder), which are left as they are, to be asked again. A file moved inside a volume keeps its checksum. The scan
history gets a line with `status` `update` (the totals after the change); "scanned" dates count complete scans only.
Merge: the list of the newer full scan wins; when both sides only updated files since the same scan, both sides' changes are kept.
`POST /api/folders/add` takes `paths` too, chosen in the other app.

## 5. Health

**At each Read (automatic, no drive I/O beyond what macOS already knows):** I/O errors and retries,
errors per GB read, time per read, kernel I/O-error messages in the macOS log, USB link below the
enclosure's capability, hubs, hardware/volume changes, SMART details when smartmontools is installed.

**Started by the user from the Health tab:**
- Filesystem check: `diskutil verifyVolume` per volume (only checks).
- Speed test: raw read of 256 MiB at 0/25/50/75/95 % and 300 random 4 KiB reads (~30 s).
- Surface read: every byte read once in 8 MiB chunks; unreadable areas narrowed to 1 MiB; slow chunks
  (>10× the recent median and >1 s) kept; MB/s per 1 % of the disk. Resumable; stops itself if the
  drive is disconnected or after 32 unreadable chunks in a row.
- Checksum verification: comes with file lists.

Raw reads go through `/dev/rdiskN`, which only root may open. Apple's `/usr/libexec/authopen` opens it
read-only after the admin password and passes the open file back to the app (`-stdoutpipe`); the reading
then happens inside the app, under the app's Full Disk Access permission (needed on recent macOS). No
code of this app runs as root. A surface read saves its state every few seconds in
`~/Library/Application Support/BackupManager/jobs/`; quitting the app pauses it, and it resumes from there.

**Verdict** (Drives page and Health tab; rules in `visualizer/app.js`, `RULES`):
- *At risk:* SMART failing, I/O errors at the last reading, reallocated/pending/uncorrectable sectors,
  SSD wear ≥ 90 % or spare ≤ 10 %, unreadable areas or a failed surface read, filesystem problems, size changed.
- *Watch:* retries, log errors, link below capability, serial/enclosure/volume changes, CRC errors,
  temperature ≥ 50 °C, ≥ 40,000 power-on hours, reads 2× slower than the drive's own median, speed
  ≥ 20 % below the first test or random access 50 % slower, errors in ≥ 2 earlier readings, HDD ≥ 5 years
  old, not powered for over a year, symptoms noted in the last year.
- *Shown, no effect on the verdict:* hubs, never/long-ago checks, age ≥ 3 years, unknown purchase date,
  drives of the same model bought within 90 days (copies on them may fail together).
