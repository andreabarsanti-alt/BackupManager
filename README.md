# BackupManager

A small macOS app ("Backup Manager") that keeps a record of your backup drives. The app is a
front end; the record is a small text database in `data/`, kept on the **`backupmanager` branch** of the
private **AppData** repository (one data repository for all my apps, one branch per app; the code is
here). Any account or Mac with the app and a checkout of that branch sees the same history.

The previous, larger version (backups, file lists, checksums, speed tests, archive, advice)
is kept in git under the tag `v0-legacy`. This version starts again with one tab.

Design: [docs/DESIGN.md](docs/DESIGN.md).

## What it shows

**Drives**:
- **Connected now:** every external drive macOS sees, recorded or new, with a **Read** button.
  Reading records the drive's hardware, its volumes, space and health at that moment.
- **All drives:** every drive ever read, with model, serial, size, HDD/SSD, volumes, space
  and health at the last reading, connection and date.
- **Drive detail** (click a row): disk and USB enclosure identity, your details (label, location,
  purchase date, notes), volumes, and every reading over time.
- The **Health** column shows the overall verdict: Healthy / Watch / At risk.

**Health**: every drive's verdict with its reasons; per drive, what each Read collected, SMART,
history and symptoms you noted, and the checks you start yourself: filesystem check, speed test
and surface read (the last two ask for your admin password; they only read).

Reading uses macOS only (diskutil and the hardware registry). No file on a drive is opened,
and nothing on a drive is written.

**Volume content**: scan a connected volume (every file with size and date, libraries included;
hidden and system files counted), browse its folders, search all volumes, see what changed per scan.

**Backups**: a primary volume and its copies, suggested by the app and confirmed by you; each copy is
compared file by file (identical, missing, different, moved, extra).

**Mac folders**: folders on a Mac that need backing up, added with a folder picker, scanned like a
volume; each shows how many files have no copy on any drive yet, and which are on a drive only in a
folder with a different name; a FreeFileSync job copies the missing ones to a drive you choose. Remove a folder from the list once it
is safely on the drives (the folder itself is never touched). Kept in git for every account and Mac.

**Super drive**: all scanned volumes merged into one tree; each file shows where it is and how many
copies exist anywhere. Files with only one copy are highlighted. **Arrange…** gives it your own folder
structure: create folders and drag folders from the drives into them (a view; drives are untouched).

**Copies**: files with one copy, two, or more than two. For those with more than two, what can go: from a Mac
when a backup's primary and copy hold them, from a drive outside that backup, or from one of two backups that both
hold them (you choose). Each is a FreeFileSync job that sends exactly those files to the Trash once you review it
and press Synchronize.

**Checksums** (Health): a SHA-256 fingerprint of every file, about once a year, to catch files that changed
silently; Backups then show copies verified by content.

## Repository layout

| Path | What it is |
|---|---|
| `app/` | Swift package: the app (AppKit window + WebKit view) |
| `visualizer/index.html`, `app.js` | The page shown inside the app |
| `scripts/build-app.sh` | Builds `build/Backup Manager.app` and `build/BackupManager.zip` |
| `scripts/release.sh` | Makes a release (version, tag, GitHub release) |
| `scripts/make-icon.swift` | Draws the app icon (`app/AppIcon.icns`) |
| `data/…` (AppData, branch `backupmanager`) | The recorded data, below |
| `data/disks.json` | One record per physical disk |
| `data/volumes.json` | One record per volume (by volume UUID), linked to its disk |
| `data/readings/<disk id>.jsonl` | One line per reading of that disk |
| `data/checks/<disk id>.jsonl` | One line per check you started (filesystem, speed, surface) |
| `data/files/<volume UUID>.tsv` | Every file on the volume: path, size, modification time (sorted) |
| `data/scans/<volume UUID>.jsonl` | One line per content scan: totals, types, skipped, changes |
| `data/backups.json` | Backups: primary volume and copies |
| `data/folders.json` | Mac folders to back up (per Mac and account) |
| `data/settings.json` | Optional: `show_first` folders (default PHOTOS) |

## Build

Needs the Xcode Command Line Tools (`xcode-select --install`); full Xcode is not required.

```sh
scripts/build-app.sh
open "build/Backup Manager.app"
```

The app is universal: it runs on Apple silicon and Intel Macs (macOS 13 or later).

## First launch on a Mac (or in another account)

1. Install: download `BackupManager.zip` from the latest release on GitHub (signed in), unzip, and
   move **Backup Manager** to **Applications** (one copy there serves every account on the Mac).
   The app is not signed with an Apple Developer ID: the first time, macOS blocks it; open
   **System Settings → Privacy & Security** and click **Open Anyway**.
2. Git and GitHub access in that account: git comes with the Xcode Command Line Tools
   (`xcode-select --install`); sign in once with `gh auth login` (GitHub CLI, `brew install gh`) so git
   can reach the private repository.
3. Open the app: **Clone from GitHub…** checks out the `backupmanager` branch of AppData into a `BackupManagerData` folder
   (or **Choose Folder…** if it is already there). The choice is remembered per account
   (*Change Data Folder…* in the app menu).
4. For speed tests and surface reads: **System Settings → Privacy & Security → Full Disk Access**,
   turn on Backup Manager (per account; again after installing a new version).

## Help

The **Help** menu opens a help page inside the app: installing for another account or Mac, Full
Disk Access, where the data is, privacy, updates, drive formats and how copies are counted.

## Releases and updates

`scripts/release.sh 1.2.0 "notes"` sets the version, builds, tags `v1.2.0` (the tag message is the
release note), pushes and publishes a GitHub release with `BackupManager.zip`. At launch (and from **Backup Manager → Check for Updates…**) the app asks GitHub for the latest release (public
repository, no sign-in). When a newer version exists it shows a banner with **Download & Install**: the app
downloads `BackupManager.zip`, replaces itself in /Applications (asking for an administrator password only when the
installed copy belongs to another account) and restarts.
The data repository (your own private one; mine: `AppData`, branch `backupmanager`) is a setting: entered
when cloning and shown or changed with **Backup Manager → Data Repository…**.

## How data is recorded and synced

- **Read** (or **Read all**) records the drive and commits `data/` to git automatically.
  So do edits and **Forget**.
- **Scan** lists a volume's files and, when complete, also reads its drive, so the drive's used and free space match
  the files just listed; both go in one commit.
- **Sync** commits anything pending, pulls (rebase) and pushes, so other Macs get the data.
- If two Macs recorded the same drive before syncing, Sync stops and changes nothing. Two buttons then appear
  next to it: **Merge…** combines both (every reading, scan and check from both sides in time order, the later
  of two dates, the file list of the newer scan, checksums of both; any other value both changed keeps this
  Mac's and is listed) and pushes; **Use GitHub's Data…** drops this Mac's unsynced changes (git keeps them as
  `refs/backup/backupmanager-<time>`). Any other conflicted file stops the merge with nothing changed.

## Command line

```sh
B=app/.build/release/BackupManager          # or "build/Backup Manager.app/Contents/MacOS/BackupManager"
$B --print-connected                        # what macOS reports for connected drives (records nothing)
$B --print-disk /                           # the same for the disk holding any mount point
$B --read <mount> [--data <folder>]       # read and record the disk holding that mount point, commit
$B --read-all [--data <folder>]             # read and record every connected drive, commit
$B --print-drives [--data <folder>]         # the JSON the page receives
```
