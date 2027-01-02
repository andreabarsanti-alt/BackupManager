# Backup Manager

A small macOS app that keeps a record of your backup drives: what they are, how healthy they are, what is on
them, and whether every file has a copy. It only reads drives (except for moving empty folders and video caches to the Trash when you ask); copying and deleting are done by you, in
FreeFileSync, from jobs the app prepares.

The code and releases are here. The record itself is a small text database in a private git repository of your own,
so every account and Mac with the app and a checkout of it sees the same history.

How it works inside (data files, rules, decisions): [docs/DESIGN.md](docs/DESIGN.md).

## The tabs

- **Drives**: every external drive connected now, with a **Read** button, and every drive ever read. Reading records
  hardware, volumes, space and health at that moment, from macOS only: no file on the drive is opened. Click a
  drive for its identity, your details (label, location, purchase date, notes), volumes and all its readings.
- **Health**: each drive's verdict (Healthy / Watch / At risk) with its reasons, symptoms you noted, and the checks you
  start yourself: filesystem check, speed test, surface read (the last two ask for your admin password), and
  **checksums**, a SHA-256 fingerprint of every file, about once a year, to catch files that changed silently.
- **Backups**: a primary volume and its copies, suggested by the app and confirmed by you. Each copy is compared file by
  file (identical, missing, different, moved, extra), and marked as verified by content where checksums match.
  Previews, renders and caches that Lightroom, Photos, Final Cut and iMovie make again are not needed on a copy.
- **Volume content**: scan a connected volume (every file with size and date; in photo and video libraries only the
  originals; hidden files included, system files only counted), browse its folders, search all volumes, see what changed per scan.
  When a drive is connected, the app tells whether its files changed after its last scan (from the change log macOS keeps on
  the drive), and the other tabs ask for a rescan when they would use a scan that is out of date.
  **Move data between drives**: tick folders and choose the backup they go to. A draft shows what each drive would have free, with its
  Trash, before anything happens. Then FreeFileSync copies, the app checks the content of every new copy, and FreeFileSync deletes the old files.
- **Mac folders**: folders on a Mac that need backing up. Each shows how many files have no copy on any drive yet, and
  which are on a drive only in a folder with a different name; a FreeFileSync job copies the missing ones to a drive you
  choose. Removing a folder from the list never touches the folder itself.
- **Super drive**: everything on the scanned volumes and Mac folders together, sorted by type: audio (artist, album), books
  (author, title), photos and videos (year, month, event), documents. It shows where each file is and how many copies exist;
  files with only one are highlighted. **Rules…** changes the structure, **Move folders…** is for exceptions (a view: drives
  are untouched).
- **Copies**: files with one copy, two, or more than two. For the last, FreeFileSync jobs that send the extra copies to
  the Trash: from a Mac or a drive outside a complete backup, or from one of two complete backups (you choose which).
- **Duplicates**: files that are more than once on the same physical drive (its volumes together), and the folders holding
  them. The same file on another drive is a copy, not a duplicate. **Show in Finder** opens them, and one FreeFileSync job sends
  the duplicates in all the folders you choose to the Trash.

FreeFileSync jobs do nothing until you review them and press Synchronize.

## Assistant

A column on the right, shown or hidden with **Assistant** (⇧⌘A), where you ask in your own words: "which files have only one copy, and where are they?". It searches the scans and opens pages; it can also
change a drive's details, note symptoms, read and scan drives, and prepare FreeFileSync jobs that copy, each time after you click **Do it**. It can't delete, move or copy files.

By default it is Claude through [Claude Code](https://claude.com/claude-code), signed in on this Mac with a claude.ai plan: no key and no extra cost, it counts towards the plan's
limits. It stops if Claude Code is not signed in with a plan, and, as soon as Claude Code reports it, when going on would use paid extra usage. **Settings** in the column takes another Claude model, or instead a
model on your Mac (such as [Ollama](https://ollama.com), at `http://localhost:11434/v1`) or any other service that takes OpenAI's chat completions; a key for it is kept in the Keychain. What you ask and the names, folders, sizes and dates found, and the details of your drives, are sent to whoever answers, never what is in the files.

## Install (each Mac, and each account)

1. Download `BackupManager.zip` from the [latest release](https://github.com/andreabarsanti-alt/BackupManager/releases/latest),
   unzip it and move **Backup Manager** to **Applications** (one copy serves every account on the Mac). Needs macOS 13
   or later, Apple silicon or Intel. The app is not signed with an Apple Developer ID, so macOS blocks it the first
   time: open **System Settings → Privacy & Security** and click **Open Anyway**.
2. Give the account access to your private data repository: git comes with the Xcode Command Line Tools
   (`xcode-select --install`); sign in once with `gh auth login` (GitHub CLI, `brew install gh`).
3. Open the app and choose **Clone from GitHub…** (or **Choose Folder…** if the data is already on this Mac). To share
   one folder between the Mac's accounts, put it in `/Users/Shared` as `BackupManagerData`; the other accounts then find it
   by themselves. Change these later in the **Backup Manager** menu: **Change Data Folder…**, **Data Repository…**.
4. For speed tests and surface reads, turn on Backup Manager in **System Settings → Privacy & Security → Full Disk
   Access** (per account; again after installing a new version).

The **Help** menu covers the same ground in the app, plus drive formats and how copies are counted.

**Updates:** at launch, and from **Check for Updates…**, the app looks for a newer release and offers **Download &
Install**, which replaces the app in Applications and restarts it.

## Recording and syncing

- Every reading, scan, check and edit is committed to the data folder's git repository automatically.
- A complete **Scan** also reads its drive, so used and free space match the files listed.
- **Sync** commits anything pending, pulls and pushes, so other Macs get the data. The app also does it by itself when you open it, come
  back to it, leave it or quit, and after a scan. **Backup Manager → Automatic Sync**: Sends Too, Only Receives or Off.
- If two Macs changed the same data before syncing, Sync stops and changes nothing. Two buttons appear: **Merge…**
  combines both sides and pushes; **Use GitHub's Data…** drops this Mac's unsynced changes (git keeps a backup of them).
  What wins where: [DESIGN, Sync and merge](docs/DESIGN.md#sync-and-merge).

## Development

| Path | What it is |
|---|---|
| `app/` | Swift package: the app (AppKit window + WebKit view) |
| `visualizer/` | The page shown inside the app |
| `scripts/build-app.sh` | Builds `build/Backup Manager.app` (universal) and `build/BackupManager.zip` |
| `scripts/release.sh` | Makes a release |
| `scripts/make-icon.swift` | Draws the app icon (`app/AppIcon.icns`) |

Building needs only the Xcode Command Line Tools:

```sh
scripts/build-app.sh
open "build/Backup Manager.app"
```

`scripts/release.sh 1.2.0 "notes"` sets the version, builds, commits, tags `v1.2.0` (the tag message is the release note),
pushes and publishes a GitHub release with `BackupManager.zip`.

### Command line

The data folder is the app's own unless `--data <folder>` is given (also to open the app on a scratch folder, without automatic sync).

```sh
B="build/Backup Manager.app/Contents/MacOS/BackupManager"
"$B" --print-connected          # what macOS reports for connected drives (records nothing)
"$B" --print-disk /             # the same for the disk holding any mount point
"$B" --read <mount>             # read and record the disk holding that mount point, commit
"$B" --read-all                 # read and record every connected drive, commit
"$B" --print-drives             # the JSON the page receives
"$B" --api /api/<route>         # any request the page can make; --post '<json>' or --post-file <file> sends a POST
```
