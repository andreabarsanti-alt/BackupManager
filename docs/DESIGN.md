# Backup Manager: Design

How the app works inside and why. Using, installing and building it: [README](../README.md).
Living document, last updated 2 January 2027.

1. [Purpose](#1-purpose)
2. [Principles](#2-principles)
3. [Architecture](#3-architecture): repositories, shared data folder, sync and merge
4. [Data files](#4-data-files)
5. [Health](#5-health): checks, checksums, verdict
6. [Copies and backups](#6-copies-and-backups): what counts as a copy, Backups, Mac folders, Super drive, Copies, Duplicates, FreeFileSync jobs
7. [Working with other apps](#7-working-with-other-apps)
8. [Assistant](#8-assistant)

## 1. Purpose

Keep a reliable record of every backup drive over the years (what hardware it is, which volumes it holds, how full it is,
how healthy it looks), of every file on it, and of whether each file has a copy elsewhere.

## 2. Principles

| Decision | Meaning |
|---|---|
| **Database first, app as front end** | Everything recorded lives in `data/`. The app reads drives, writes the database and shows it. Outside it are only per-account settings, this Mac's name, resumable job state and FreeFileSync jobs. |
| **The database is text, in git** | JSON, JSON Lines and TSV, sorted, so git stores and shows only what changed. Chosen over SQLite, which is a new binary blob at every commit. If fast queries are ever needed, a SQLite index can be built from `data/` locally (not in git). |
| **The app never writes to a drive** | A Read uses diskutil and the hardware registry and opens no file. Scans list files without opening them. Only checksums and raw reads (speed, surface) read content. Copying and deleting are FreeFileSync jobs the user starts. |
| **App collects, Claude analyses, the user acts** | The app is the reproducible collector, Claude is the analyst, real actions are the user's. Claude never touches the drives; it may read `data/`, and the Assistant (section 8) asks the user before each thing it does. |
| **Read collects, checks and scans are started by the user** | Read records only what macOS already knows (plus SMART and the system log). A complete scan also reads its drive, so space matches the files listed; both go in one commit. |
| **Space is information, not health** | Fullness is shown, but does not make a drive unhealthy. |
| **Files, not photos** | Content is file names, sizes, modification dates and checksums. No EXIF or other content metadata. |
| **Libraries: only the originals** | Inside application libraries only `originals/` or `Masters/` (Photos, iPhoto, Aperture, Lightroom CC) and `Original Media/` (Final Cut, iMovie) are listed. Thumbnails, previews, caches and databases are counted as "library items that are not originals" without being walked; Lightroom previews (`.lrdata`) are skipped whole. Walking whole libraries on hard drives took very long, and the originals are what matters. |
| **Hidden files are listed, system files only counted** | A name starting with a dot can be real content (an album called "...Nothing Like the Sun"), so hidden files and folders are listed like any other. Only counted: system folders at the root (`.Spotlight-V100`, `.fseventsd`, `.Trashes`, `$RECYCLE.BIN`, …; one item each, not walked), `.DS_Store`, `._*`, FreeFileSync's own files (`.sync.ffs_db`, …; each drive has its own) and symbolic links. Inside libraries, hidden folders outside the originals are skipped. The Copies tab never suggests deleting hidden files. |
| **PHOTOS first** | Top-level folders in `show_first` (`data/settings.json`) are listed first, the rest by size. |

## 3. Architecture

```
Backup Manager.app
  AppKit window ── WKWebView ── visualizer/index.html, app.js (UI)
        │  window.webkit.messageHandlers.api (method, path, body) → JSON
        ▼
  API.swift ──► Database.swift ──► data/ (text files, git)
     │     └──► Git.swift (commit after each change), AutoSync.swift (sync = pull + push, by hand and automatic), Merge.swift (Merge… / Use GitHub's Data…)
     └──► Hardware.swift + Connection.swift (diskutil, IORegistry)
```

Swift package in `app/`, macOS 13+, no dependencies. smartmontools is used when installed. Calls to diskutil give up after
10 s, so a drive that dropped off uncleanly cannot freeze the app (shown as "macOS is not answering about …"). Every 5 s the app
compares the kernel's mount table with the volumes it has recognized and asks macOS again when they differ, so a drive
that was slow to answer, or whose mount notification was missed, still appears without reopening the app.

### Repositories

- **Code and releases**: this public repository, `main`, tags `v1.2.3`. The app checks GitHub's latest release without
  signing in; Download & Install asks for an administrator password only when the installed copy belongs to another account.
- **Data**: the user's own private repository and branch, a per-account setting (default branch `backupmanager`). Mine is
  **AppData**, one data repository for all my apps with one branch per app. The branch holds only `data/`; the app's data
  folder is a checkout of it.

### Data folder shared by a Mac's accounts

The data folder can be `/Users/Shared/BackupManagerData`; a new account uses it at first launch if it exists. Its owner's
app sets group `staff`, group write and `core.sharedRepository=group`; the app's umask is 002; git gets
`-c safe.directory=<folder>` because the folder may belong to another account. `DataLock` (a lock in the process plus `flock`
on `.git/backupmanager.lock`) lets one writer in at a time across accounts, including commits and Sync. History files are
appended to, never recreated (only Merge rewrites them, keeping every line).

### Sync and merge

**Sync** commits anything pending, pulls (rebase) and pushes. On a conflict the rebase is aborted and nothing changes; the
user then chooses:

**Merge…** combines both sides (`Merge.swift`) and pushes:

| Files | Result |
|---|---|
| `*.jsonl` (readings, scans, checks) | Every line from both sides, once, in time order |
| `*.json` | Record by record, field by field: a change on one side is kept; of two dates the later; any other value both changed keeps this Mac's and is listed in the report |
| `files/…tsv` | The list of the newer full scan; when both sides only updated files since the same scan (section 7), both sides' changes |
| `checksums/…tsv`, `moves/<id>/<volume>.tsv` | Every path from both sides, the more recently checked row |
| `moves/<id>/files.tsv` | The shorter list: the side that left files out |

Any other conflicted file stops the merge with nothing changed.

**Use GitHub's Data…** drops this Mac's unsynced changes; git keeps them as `refs/backup/<branch>-<time>`.

### Automatic sync

`AutoSync.swift`; the same behaviour as in PhotoCatalog and AudioManager. The same sync as the button, in the background:

| When | What |
|---|---|
| 1 s after opening; coming back to the app (at most once a minute) | Commit, pull, push |
| Leaving the app; after a scan or check ends | The same, only if something is uncommitted or unpushed |
| Quitting | Running reads are paused and saved first (`stopAll`), then the same if something is to be sent, 5 s at most; nothing to send: at once. Skipped if a scan is still running |

- Menu **Automatic Sync**, per account (`automaticSync` in the preferences): Sends Too (default), Only Receives (never pushes), Off.
- Not while a scan or check runs. Changes from other Macs also wait while the page holds something typed or arranged but not saved
  (`pageEditing`). What waits is tried again every 15 s. The page is loaded again only when something came in.
- **Locks**: one sync at a time in a folder (`.git/backupmanager-sync.lock`, also across accounts). The data lock is held only for the
  commit and the rebase, so saving never waits for the network.
- **Offline or not signed in**: git never asks, and commands have a time limit; the last error is shown small beside "N to push".
- **Conflict**: nothing changes; `.git/backupmanager.paused` stops automatic sync for every account, with a message on the page, until Sync,
  Merge… or Use GitHub's Data… succeeds.
- **Cut short**: git and its helpers are stopped as a group. A rebase left half done is aborted at the next start or sync, before
  anything is written (what the folder held is kept as `refs/backup/interrupted-<time>`), and an old `index.lock` is removed.
- **Newer data**: if `data-format.json` (`{"version": N}`, root of the branch) on GitHub is above `dataFormat` in the code (1; the file does
  not exist yet), nothing is pulled or pushed, by hand either: the page says to update the app.
- **Off** on the command line (`--api` and the others, so also when PhotoCatalog calls), with `--data`, in development builds and with
  `BM_DEBUG`, unless `BM_AUTOSYNC=1` (tests). The app started with `--data <folder>` does not remember the folder or look for updates.

## 4. Data files

A **disk** is a physical drive. A **volume** is a mounted file system on it; a disk can hold several. A **reading** is
what was observed when the user pressed Read. A **Mac folder** is stored like a volume, with the id `MAC-<UUID>`.

| File in `data/` | Content |
|---|---|
| `disks.json` | One record per physical disk |
| `volumes.json` | One record per volume, linked to its disk |
| `readings/<disk id>.jsonl` | One line per reading |
| `checks/<disk id>.jsonl` | One line per check run |
| `files/<volume id>.tsv` | Every file: path, size, date |
| `scans/<volume id>.jsonl` | One line per scan |
| `libraries/<volume id>.jsonl` | One line per measurement of the libraries, after a scan |
| `checksums/<volume UUID>.tsv` | SHA-256 of every file |
| `backups.json` | Primary volumes and their copies |
| `folders.json` | Mac folders to back up |
| `moves.json`, `moves/<id>/` | Moves between drives under way: their files, and what the check read |
| `layout.json` | How the Super drive sorts files |
| `settings.json` | Optional: `show_first` (default `["PHOTOS"]`) |

### disks.json: `{ "<disk id>": DiskRecord }`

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

A connected disk is matched to a record by disk serial, else by any of its volume UUIDs, else (no disk serial on either
side) by enclosure serial and size.

### volumes.json: `{ "<volume UUID>": VolumeRecord }`

`uuid`, `disk_id`, `name`, `filesystem` (e.g. "Journaled HFS+"), `filesystem_type` (e.g. hfs), `case_sensitive`,
`journaled`, `encrypted`, `size_bytes`, `first_seen`, `last_read`, `obsolete` (see below). APFS volumes are traced through their container to the
physical disk.

### readings/

`read_at`, `device` (e.g. disk4), `bus_protocol`, `smart_status`, `io` {read/write errors and retries, bytes, operations,
read time and latency in ns, counted by macOS since the disk was connected}, `smart` (smartmontools, optional), `log` {since,
count, lines: kernel I/O-error messages for this disk since it was mounted, at most 24 h, not before the previous reading},
`connection` {link speed, USB version, hubs, below_capability, summary}, `changes` [hardware or volume changes since the
previous reading], `volumes` [{uuid, name, mount, device, mounted_at, total/used/free bytes}]. For APFS volumes
sharing a container, used is the volume's own data and total is used + free (the most it can grow to), not the container's size.

### checks/

`type` (fsck | speed | surface | checksum), `started_at`, `finished_at`, `status`, `summary`, `device`, and per type:
`output` (diskutil verifyVolume report), `speed` {zones: MB/s at 0/25/50/75/95 %, random 4 KiB ms avg/p90}, `surface` {bytes
done/size, unreadable 1 MiB regions, slow chunks, MB/s per 1 % zone, status}, `checksum` (one line per run or pause).

### files/

`path ⇥ size ⇥ mtime`, one line per file, header line first, sorted by path (UTF-8 byte order), paths in Unicode NFC (same
name on HFS+, APFS and exFAT), tab/newline/backslash escaped as `\t` `\n` `\\`. Rewritten at every complete scan, so git
history shows exactly which files were added, removed or changed. Over 50 MB it is split into
`files/<volume UUID>/<top-level folder>.tsv` (GitHub refuses files over 100 MB). Folders are not stored: the app builds the
tree from the paths.

### scans/

`scanned_at`, `duration_s`, `status` (complete | stopped | failed | update, see section 7), `device`, `mount`, `volume_name`,
`files`, `bytes`, `folders`, `by_kind` {kind: {files, bytes}}, `skipped` {system, ds_store, apple_double, other_hidden, links,
library_other: {files, bytes}}, `errors` (unreadable folders), `damaged` (≤ 200 paths) and
`damaged_count` (files named in a folder whose record cannot be read; absent when none), `added` / `removed` / `modified` {files, bytes, examples (≤ 200
paths)} versus the previous list. A stopped scan keeps the previous list. `used_bytes`: space used on the volume; `unlisted`
[{kind (trash | system | library), name, files, bytes, unreadable}]: where the space not listed is (until version 1.7.0; now in
`libraries/`). `log_point` {log, event}: the place in the volume's change log when the scan began (since 1.10.0).

### libraries/

`libraries/<volume id>.jsonl`, one line per measurement after a complete scan of a drive: `scanned_at` (the scan it completes), `at`,
`libraries` [{name, files, bytes, disk_bytes, unreadable, cache {files, bytes}}]: what each application library holds besides the originals
the scan listed (`cache`: the part the app makes again; absent before 1.8.1); `unlisted` [{kind, name, files, bytes, unreadable}]: where the space not listed is, when it is much.

### checksums/

`path ⇥ size ⇥ mtime ⇥ sha256 ⇥ checked`, sorted by path. Rules in section 5.

### backups.json: `{ "<primary volume UUID>": BackupRecord }`

`id` (= primary UUID), `name`, `primary`, `copies` [volume UUIDs], `created`. A volume belongs to one backup at most.

### folders.json: `{ "MAC-<UUID>": FolderRecord }`

`id`, `name`, `path` (absolute), `machine` (the Mac's name), `machine_id` (hardware UUID, reference only), `user` (account),
`added`. Every account and Mac sharing the data sees the folders; one is scanned only from its own Mac and account. Removing
a folder from the list deletes the entry and its file list (git keeps the history); the folder itself is never touched.

**The Mac's name** identifies the Mac: a folder is "on this Mac" when its `machine` equals this Mac's name. The user chooses
the name (asked at first launch, prefilled with the computer name; menu **This Mac's Name…**). It is stored outside the data,
in `/Users/Shared/.machine-name` (one line, mode 664), shared by every app and account on the Mac and never synced. Renaming
updates this Mac's folders. Folders whose `machine_id` is this Mac's hardware UUID take its name (this adopts folders recorded
before names existed). A replacement Mac may take an old Mac's name and with it its folders.

### moves.json: `{ "<id>": MoveRecord }`

`id`, `source` (volume the folders were chosen on), `sources` (its backup's volumes, `source` first), `dest` (backup id), `dests` (its volumes),
`folders` ("" = everything), `created`, `order`, `files`, `bytes`. `moves/<id>/files.tsv`: the files, fixed when the move starts, as in
`files/`. `moves/<id>/<volume>.tsv`: what the check read there, as in `checksums/`; a file that could not be read has `error: why` for
its SHA-256. All of it is removed when the move is finished or no longer followed (git history keeps it).

### layout.json

`rules` [{type, match, to}] (absent = the standard ones, `Layout.standard`), `moves` [{from, to}] (folders shown elsewhere) and
`folders` (folders the user made, also empty). How they apply: section 6, Super drive.

## 5. Health

**At each Read** (no drive I/O beyond what macOS already knows): I/O errors and retries, errors per GB read, time per read,
kernel I/O-error messages in the macOS log, USB link below the enclosure's capability, hubs, hardware and volume changes, SMART
details when smartmontools is installed.

**When the app reads by itself:** after every scan of a drive (also one you stopped) and every finished check. A reading after a check is marked
`after` and left out of the time-per-read comparison, which the check's own reads would distort. While a drive is connected, Drives
shows its space as it is now, not as in the last reading.

**After each scan** (`Space.swift`): the space used is compared with the files listed. When over 10 GB and over 5 % of it is not
listed, the folders the scan did not walk (every account's Trash, system folders) are measured, and a large
Trash, large system folders or space that nothing accounts for are shown in yellow under the drive's space. This does not change the
health verdict: it says nothing about the drive's condition. For older scans the drive's last reading is used.

**Libraries** (`Libraries.swift`): after every complete scan of a drive, what each library holds besides its originals is counted. The scan
is saved and committed first, because this can take minutes on a slow drive; it can be skipped, and the scan stays complete.

**During each scan**: macOS leaves files whose record is lost out of a folder's listing without an error, as if they were deleted. So
each folder's names are counted against the files listed, and any name that cannot be read is reported as damaged.

**Started by the user:**
- Filesystem check: `diskutil verifyVolume` per volume (only checks).
- Speed test: raw read of 256 MiB at 0/25/50/75/95 % and 300 random 4 KiB reads (~30 s).
- Surface read: every byte read once in 8 MiB chunks; unreadable areas narrowed to 1 MiB; slow chunks (>10× the recent median
  and >1 s) kept; MB/s per 1 % of the disk. Stops itself if the drive is disconnected or after 32 unreadable chunks in a row.
- Checksums: below.

**Raw reads** go through `/dev/rdiskN`, which only root may open. Apple's `/usr/libexec/authopen` opens it read-only after the
admin password and passes the open file back to the app (`-stdoutpipe`); the reading then happens inside the app, under its Full
Disk Access permission (needed on recent macOS). No code of this app runs as root.

**Long jobs:** surface reads and checksums save their state in `~/Library/Application Support/BackupManager/jobs/` (surface
every few seconds, checksums every minute); quitting the app pauses them and they resume from there. While checks or scans run,
the app keeps the Mac from idle sleep.

### Checksums

Started per volume; covers the files of the volume's last scan, read with the cache bypassed.
- First run: baseline. Later runs: same size and date but a different SHA-256 → *changed silently* (reported, old fingerprint
  kept, drive At risk); new size or date → new fingerprint (an edit).
- A file that fails because the drive vanished (ENXIO/ENODEV, or the device is gone) stops the run as *interrupted* instead of
  counting as unreadable, and is read again on resume. The kernel's recent disk/USB messages are saved with the run ("Why it
  stopped"), and a read error before the disconnect marks the drive Watch.
- Backups: identical files whose fingerprints match on both volumes are *verified*; different fingerprints are flagged.

### Obsolete volumes

After a reformat the drive has a new volume, and the old one stays on record. **Mark obsolete** (drive page, Volumes; offered
for a volume missing from the last reading) says it no longer exists: `obsolete` = when. Its checks and scans stay as history, but its
files no longer count as copies (Copies, Super drive, Mac folders, Search), and damage found on it means Watch instead of At risk. A copy
leaves its backup, and the drive's only other volume outside a backup takes its place; a primary must change role first. Undo clears
the mark (**Not obsolete**), and so does a new reading that finds the volume. Obsolete volumes are hidden: closed below the list in Volume content and on the
drive page. **Remove for good** there deletes the volume's entry, file list, scans and checksums; the drive's readings and checks stay, so
filesystem or checksum damage found on it still counts for the drive. Git history keeps the rest.

### Changed since the scan

`ChangeLog.swift`. macOS logs changes on each volume (`.fseventsd`, read with the FSEvents API); the log travels with the drive. A scan
saves the log's ID and last entry before it starts. For a connected volume, `/api/changes` reads the entries after that place, ignores
what a scan does not list (`Scanner.walks`, `Scanner.lists`: the same rules as `scan`), lists only the folders touched (with their content
when a folder was created, moved or renamed) and compares them with the file list. So a touched file that ends up the same is no change.
- *unchanged* needs proof that the log reaches back to the scan: same ID, and an entry at least as old as the scan's place
  (old entries go first, and every mount adds one). Otherwise *unknown*, as when the space used differs by over 1 GB.
- Scans before 1.10.0 have no saved place: the last entry before the scan began is asked by date, if the log goes back that far.
- The last answers are kept per account (`~/Library/Application Support/BackupManager/changes.json`), for drives not connected; an answer
  about an older scan is dropped. Mac folders are not checked. A reading never counts as a scan.
- An answer is used again for a minute; after a FreeFileSync job was opened, the drives are looked at again whenever the app comes to the front.
- Backups, Copies and Duplicates show the volumes that are not *unchanged*, and opening a job checks again and asks first.

### Empty folders

`EmptyFolders.swift`: with `Caches.swift`, the only places where the app itself changes a drive. A connected volume is looked at when its Volume content
page is shown (about a second; nothing is stored). Empty = only empty folders and leftover files (`junkNames`, small `._` files);
anything in doubt is content: other hidden items, links, other volumes, packages, libraries, names that cannot be read. The outermost
folder is moved to the volume's Trash, after being checked again. Scans list only files, so cleaning does not make one out of date.

### Video caches

`Caches.swift`. In the Final Cut and iMovie libraries of the last scan, looked at when the volume's page is shown. `Render Files` and
`Analysis Files` of an event are offered only when it has originals, none is a link that leads nowhere, and every proxy or optimized file has one of its name. `Transcoded Media` (proxies,
optimized media) is never removed, only shown: it can be the last copy of a video, and a file name does not prove that an original is
the same one. Checked again before the content of these folders goes to the Trash; refused while Final Cut or iMovie is open. Scans never
list these files, so the scan stays right, apart from the space used.

**Trash** (`TrashFolder.swift`): the Finder does not see a Trash folder made after the drive was connected, the first time an account
trashes something there; nothing short of reconnecting (or a delete by the Finder itself) helps. For a FreeFileSync job that
deletes, the folder's absence is noted when the job is written. The app then **asks** whether to reconnect the volume (once; a notice with a
button stays after Cancel) and never does it unasked: `diskutil unmount` and `mount`, not forced. Not offered while FreeFileSync runs in any
account (between two files it holds nothing open, so macOS would let the drive go mid-job) or during a scan or check of the drive.

### Verdict

Shown on Drives and Health. Rules in `visualizer/app.js` (`RULES`, `verdict`).
- *At risk:* SMART failing, I/O errors at the last reading, reallocated/pending/uncorrectable sectors or media errors, SSD wear
  ≥ 90 % or spare ≤ 10 %, damaged files at the last complete scan, unreadable areas or a failed surface read, filesystem problems, files changed silently or unreadable
  (checksums).
- *Watch:* retries, log errors, link below capability, size/serial/enclosure/volume changes (another disk in the enclosure, not
  damage), CRC errors, temperature ≥ 50 °C, ≥ 40,000 power-on hours, reads 2× slower than the drive's own median, speed > 20 %
  below the first test or random access > 50 % slower, more than 10 slow spots, a drive that stopped responding after a read error,
  errors in ≥ 2 earlier readings, filesystem damage in the past (for good: also after a repair, or on a volume now obsolete), HDD ≥ 5 years old, not read for over a year, symptoms noted in the last year.
- *Shown, no effect on the verdict:* hubs, a known volume not mounted, never/long-ago checks, age ≥ 3 years, unknown purchase
  date, drives of the same model (or enclosure) unless bought more than 90 days apart (copies on them may fail together).

## 6. Copies and backups

**What counts as a copy** (Super drive, Mac folders, Copies): a file with the same name, size and date, in a folder with the same
name; the rest of the path may differ (PHOTOS/2019/a.jpg and Backup/2019/a.jpg). A renamed file is never a copy. The number of
copies is the number of different *physical drives* holding one: duplicates on the same drive, on the same or another volume, are
not counted or listed. A Mac counts as one drive. Backups instead compare path by path.

### Backups

The app suggests pairs among volumes in no backup: by name (the copy's name is the primary's plus a marker such as BCKP, BCKUP,
BACKUP, COPY, B, 2), else by content (≥ 50 % of the smaller volume's files have the same path and size on the other); the user
confirms.

A copy is compared with its primary from the last complete scans: files with the same path are *identical* (same size and date)
or *different*; the rest are *missing on the copy* or *only on the copy*, except pairs with the same name, size and date in
different folders, which are *moved*. Shown per top-level folder. Verdict: missing files → Incomplete; different, moved or only
on the copy → Watch (yellow); otherwise Identical. Inside libraries only the originals are compared this way; the rest is compared by
number of files and size: fewer files on the copy → Incomplete, other differences → Watch, and a last scan without this measurement →
Watch (never Identical). What the apps make again does not count (`Libraries.isDisposable`, `isCache`): Lightroom's previews and helper
`.lrdata`; `Render Files`, `Analysis Files` (not `Transcoded Media`: a proxy may be kept instead of its original) in Final Cut and iMovie libraries; `resources/derivatives` and
`resources/caches` in Photos libraries. Databases, edited versions and exports do count. Measurements without `cache` are compared whole
(except the `.lrdata`), until both drives are scanned again. A warning appears when the two scans are more than 30 days apart.

### Mac folders

A file is *backed up* when a drive volume holds a copy of it. The Mac folder's own name is the parent of its top-level files, so
a folder `Trip` matches `PHOTOS/Trip/…` on a drive. A file with no copy but with the same name, size and date in a folder with
another name is *in a different folder*: shown apart (with where it is), not counted as backed up. Only the Mac folders' own keys
are looked up in other folders, so this index stays small.

### Super drive

Every scanned volume and Mac folder in one structure, sorted by the app (`Sorter.swift`, `Layout.swift`). A view only: no file is
opened and nothing on the drives changes. Each file shows where it really is and its number of copies; files with only one are
highlighted, per folder.

**Rules** (Rules…): an ordered list; the first that fits a file's type and folder names says where it goes, e.g.
`Photos/{year}/{month}/{event}`. A level whose field is unknown is left out; a file no rule fits goes to `Other/<path>`. Preview
counts what would change before saving.

- **Type**: from the extension, then the folder. Covers, booklets and logs go with their album, everything in a book folder with the
  book, sidecars with their photo. All videos are videos, Live Photo clips too. Everything in a Final Cut or iMovie library is a
  *project*, kept whole.
- **Date**: PhotoCatalog's date taken when its data folder (`PhotoCatalogs`) is beside this one, matched by path and valid for every
  copy of the file; else the date in the folder names, else in the file name, else the file's date. Dates before 1990 are not believed.
- **Event**: the first telling folder name below the date, else below a folder such as Photos; camera folders and generic names
  (`plain`) are skipped.
- **Artist, album, author**: from the folder names (`Artist/Album`, `[1969] - Album - Artist`, `Artist - Album` when the artist is
  known from other folders, Calibre's `Author/Title (id)`); else Unknown artist / Unknown author.

**Moved folders** (Move folders…): exceptions. A folder made by the rules is shown elsewhere, renamed or merged into another; the
longest matching path wins. Files that later land in it follow.

Two different files can have the same name in one folder: both are listed. Copies are counted on the real paths, so rules and moves
never change them.

### Copies tab

`Copies.swift`. Each file once (the entry with the first of its copies' paths), by number of copies: 1, 2, more than 2, with where
they are, by folder, and the files. For files on 3+ drives, a backup is *complete* for a file when its primary and every copy hold
it. What can go:
- With a complete backup: copies in Mac folders (*mac*) and copies on drives outside every complete backup (*extra*).
- With two or more complete backups: the copies of the one the user chooses (*backup*, one job per volume of that backup).
- With none, nothing is suggested.

### Duplicates tab

`Duplicates.swift`. Files that are more than once on the same **physical drive**: the active volumes of a drive are taken together,
and so are a Mac's scanned folders (a listed folder inside another counts its files once). The same file on two drives is a copy,
never a duplicate. Same rule as copies (`SuperTree.copyKey`), on the real paths. Per drive: the files, their extra copies beyond
the first, the groups of folders holding the same files, and the largest 1,000 files. Groups drop the end the paths have in common
(`Books/Sheet Music/Real Books` and `Mobile/Sheet Music/Real Books` → `Books` and `Mobile`), so one job covers a whole tree. The
user chooses the folders to remove duplicates from, in any number of groups; at least one folder of each group keeps its files. One
*delete* job covers all the choices (one per volume, when a drive has several). When the job is written, each file and at least one other
copy in a folder not chosen (another file, not a hard link) must be on the drive with the scanned size and date, or the file is left out: after
one job has run, a job for the other folder cannot remove the last copy. Two jobs opened together can: the page says to finish one first.

### Moving data between drives

`Moves.swift`, `#/content/move`. Folders ticked in Volume content go from one backup to another, in the same folders. **What goes where, and how
full a drive gets, is the user's choice**: the app suggests and ranks nothing, and refuses only what does not fit.

**Draft.** Kept in the page (`localStorage`), not in the data. For each drive: free now, in the Trash, free once copied, free at the end (old
files deleted, Trash emptied).
- Free space is what macOS reports, so a Trash counts as used. It is measured per account on connected drives; one that can't be read is
  *unknown*, never zero. For a drive not connected, the last reading counts; if a later scan listed more than was used then, the scan does.
- Volumes of one APFS container share their space. When that is not known (not connected), what is used counts for both, what is freed for one.
- State of a move: *fits*; *fits after move N* (which must be finished, its Trash emptied); *only after emptying the Trash*; *does not fit*. Moves
  under way keep their room, and the space they will free is not counted on.
- The destination needs a copy on another physical drive, and a scan of every volume.
- Left out: files in libraries (scans list only the originals), names the filter could confuse (`unambiguous`), files whose place is taken by a
  different one, files already in another move. Hidden files go too: the user chose the folder.

**Steps.** (1) *missing* job from the source to each new drive. (2) The app reads the files of the move (SHA-256) on the source and on each new
copy, dropping what macOS holds of them in memory first. Copying a file again cancels what was read. A source file whose fingerprint differs from
its checksum in Health is a problem, not a match. (3) *delete* job for each source drive: only when **every** file has the same content on the source and
every new copy, and with all the new copies connected; each file is looked at once more, and must be on another device. (4) The user empties the Trash.
Files with a problem block step 3 until solved or left out of the move. Progress comes from the file lists, which follow through `recheck`
(section 7) when the page is opened and with **Look again**, so no rescan is needed.

FreeFileSync has no "move" that deletes the source, hence the separate jobs. Lightroom catalogs keep the old paths (PhotoCatalog's Moved… changes them).

### FreeFileSync jobs

`FreeFileSync.swift`. The app never copies or deletes files: it writes a `.ffs_gui` job (in
`~/Library/Application Support/BackupManager/freefilesync/`), opens it, and the user reviews it and presses Synchronize. Each job is
limited by its include filter to the files found by the last scans. Volumes are found by UUID and the job uses their current mount
points, so they must be connected.

| Job | From | What it does |
|---|---|---|
| *missing* | Backups, moves (each file by name) | Left-only → copy, nothing else. Application libraries with missing files are included whole, since scans list only their originals |
| *update* | Backups | Left newer → replace, old version to the Trash |
| *moved* | Backups | The primary's path is copied and the old path on the copy goes to the Trash. Special characters (`;`, `*`…) become `?` in the filter; such a name is included only if its pattern matches no other scanned file or folder on either drive (`unambiguous`) |
| *keep* | Backups | Files only on the copy: right-only → copied to the primary, nothing else. A library is copied whole, and only if the primary has none there and none of its files are elsewhere on the primary |
| *remove* | Backups | The alternative to *keep*: right-only → Trash of the copy. Each file is listed by name, never a folder; files inside libraries and names that cannot be filtered exactly are left out |
| *folder* | Mac folders | Copies the files with no copy (optionally also those in a different folder) to `/Volumes/NEW DRIVE/<folder name>`, a placeholder: the user picks the drive in FreeFileSync. Only adds; a folder whose files are all missing is one filter item |
| *delete* | Copies, Duplicates, moves | Left = an empty folder (`Empty (keep empty)` beside the jobs, refused if not empty), right = the volume's mount or the Mac folder; right-only → delete to the Trash. Each file is listed by name, never a folder, so files added since the scan are not touched. Files inside libraries and names that cannot be filtered exactly are left out |

## 7. Working with other apps

**`POST /api/files/recheck {by, paths}`** (`Recheck.swift`). PhotoCatalog keeps no file lists of its own: it reads these. When it
moves, copies or changes files it names their absolute paths here (from the command line: `--api /api/files/recheck --post-file
<json>`), and the lists follow without a scan. Each path is looked at, never taken on trust: a file that is there is added or updated,
one that is gone is removed, by the same rules as a scan. A file moved inside a volume keeps its checksum.

Answer: `added`, `removed`, `modified`, `same`, `outside` (in no scanned drive or folder) and `not_done`: paths that can't be seen now
(drive not connected, or another drive with its name; another Mac's folder), which are left as they are, to be asked again.

The scan history gets a line with `status` `update` (the totals after the change); "scanned" dates count complete scans only.

**`POST /api/folders/add {paths}`** adds Mac folders chosen in the other app.

## 8. Assistant

`Assistant.swift` and `visualizer/assistant.js` are the same in PhotoCatalog, BackupManager and AudioManager (but for the app's name in the first): change all three together. What the model can do here is in
`assistant-tools.js`. The page has the conversation (in memory only) and the loop; the app only asks the service (`assistant/send`, `stop`, `settings`).

- **Tools** are the page's own requests. One that changes something has `prepare` (checks, and counts by itself) and `ask`: it runs only after the click on **Do it**, since file names come from anywhere and may
  try to steer the model. Keep it so for new ones.
- None deletes, moves or sends to the Trash, and the only FreeFileSync jobs it can open are those that just copy (*missing*, *folder*).
- **Claude Code** (`cli`, the default): `claude -p` for each step, without its own tools, settings or saved sessions, answering by a JSON schema (`say`, `calls`). It gets a clean environment, so that no key in it is used.
  It must never cost extra: `Assistant.plan` refuses before each request unless Claude Code is signed in with a claude.ai plan, and `noteLimits` stops until the limit resets once extra usage is in use, or is allowed and 95 % of the
  plan is used. Claude Code tells this only with an answer, so the one that crosses the limit can't be held back.
- **A local model or another service** (`openai`): OpenAI's chat completions with tools. The key is in the Keychain, one per address, so it never goes to another service or back to the page. https only, but for this Mac; no redirects.
- The history is only added to, and every tool call gets a result, also when stopped. Saving the settings starts a new conversation.
- Test: `ASSISTANT_TEST='{"kind":"openai","base":"http://127.0.0.1:<port>/v1","model":"x"}'` (environment) uses a made-up service, without the settings and the Keychain.
