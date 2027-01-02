# MacBackup4Dev

> Back up a developer's Mac — projects, dotfiles, editors, AI tools, databases, recoverable apps
> and program inventories — to an external disk, and rebuild a new Mac from it, one safe phase at
> a time. Native menu-bar app, no Full Disk Access. Formerly **RustyMacBackup**.

Built for developers who live in the terminal. Not a replacement for Time Machine — a complement
to it, and an onboarding tool for the next Mac.

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-blue) ![Swift](https://img.shields.io/badge/Swift-5.9-orange) ![License](https://img.shields.io/badge/license-MIT-green) [![Release](https://img.shields.io/github/v/release/Roberdan/MacBackup4Dev)](https://github.com/Roberdan/MacBackup4Dev/releases/latest)

<p align="center">
  <img src="docs/screenshots/menu.png" width="330" alt="MacBackup4Dev menu: protected, last complete backup 2 hours ago, 14-day history, actions">
  &nbsp;&nbsp;
  <img src="docs/screenshots/first-launch.png" width="520" alt="First launch: the developer environment found on this Mac, grouped, credentials never pre-selected">
</p>

<p align="center"><em>The menu-bar panel, and the first launch choosing what to back up (sample data).</em></p>

## First launch

The app finds your development environment by itself (under a second) and lets you choose:

- **Projects:** every folder with git repositories (`~/GitHub`, `~/Developer`, `~/code`, or any
  other), counted per folder; uncommitted work included. Cloud folders (OneDrive, Dropbox,
  iCloud) and links into them are never walked.
- **Terminal and shell, Git and SSH, editors and IDEs** (VS Code, Cursor, Zed, Neovim, Helix,
  Xcode, JetBrains settings without plugins), **AI assistants** (Claude Code, Copilot, Codex,
  Gemini, Cursor…), **languages and package managers**, **cloud and containers**, every tool in
  `~/.config` one by one.
- **Local Postgres databases**, dumped consistently with `pg_dump` (databases that look like
  tests are not proposed).
- **Credentials** (SSH keys, tokens, `~/.config/gh`, anything named secret/token/credential)
  are listed apart and never selected for you: the backup disk may not be encrypted.
- **Applications:** each backup discovers apps in `/Applications` and `~/Applications`,
  including one grouping folder, and saves portable bundles automatically. Ordinary local
  app preferences and support folders are offered separately in **Dati delle applicazioni**,
  off by default; confirm them in **Scegli dati**.
- **Other installed programs** (Homebrew formulae, App Store apps, VS Code extensions,
  global npm / uv / pipx / cargo packages) retain reinstall inventories. Apps requiring
  their original installer are identified rather than presented as working copies.

Then choose the disk and how often (every hour, every 6 hours, nightly, or by hand) and the
first backup starts. On a new Mac with a backup disk attached, the first screen offers
**"Questo è un Mac nuovo"** instead: the guided restore below.

---

## Why

Time Machine doesn't work on MDM-managed Macs. iCloud doesn't back up `~/.ssh` or `~/GitHub`. Cloud sync services fight with `node_modules` and `.git`. Git doesn't back up your shell config.

MacBackup4Dev solves the problem that every developer has but nobody talks about: **your muscle memory lives in dotfiles, and they're never backed up.**

---

## How It Works

```
External Disk
└── MacBackup4Dev/
    ├── 2026-03-20T14:32:00/    ← snapshot (hard-linked, incremental)
    │   ├── .zshrc
    │   ├── .gitconfig
    │   ├── .ssh/config
    │   ├── .config/nvim/
    │   ├── GitHub/MyProject/
    │   └── _rustymacbackup/applications/
    │       ├── catalog.json   ← app versions, copy state and local-data coverage
    │       └── system/Shoji.app/
    ├── 2026-03-19T08:00:00/    ← yesterday (unchanged files = zero extra space)
    └── status.json             ← live progress / last result
```

Each backup creates a timestamped snapshot. **Unchanged files are hard-linked** from the previous snapshot — so 100 snapshots of a 2 GB config tree might use only 2.1 GB total. Changed files are copied with full attribute preservation (`copyfile()` with DATA|XATTR|STAT|ACL flags).

**Incremental file data does not mean a constant-time backup.** Each run still scans the
configured sources and creates the new snapshot's hard links. Unchanged Git bundles are
also reused. By default, databases still use **full copies on every run**: SQLite's
online backup and PostgreSQL's `pg_dump`. PostgreSQL 17+ also supports the explicit
[native incremental mode](#postgresql-native-incrementals) below. The file-copy byte counter
does not include database archives, Git bundles or environment capture.

> ⚠️ **`COPYFILE_CLONE` is intentionally disabled.** On macOS, APFS cloning silently becomes a destructive *move* when source and destination are on different filesystems (APFS → ExFAT/HFS+). We've seen this destroy entire home directories. We use `copyfile()` with `COPYFILE_ALL = 0x0F` only.

Backups run:
- **On demand** — menu bar button or `mb4d backup`
- **On schedule** — via macOS `LaunchAgent` (hourly, daily, or custom interval)
- **Automatically stopped** on disk eject or low battery

Hourly and other whole-minute intervals that divide a day use fixed calendar times
(hourly: at minute 00), not an hour after the previous backup finishes. Existing
interval schedules are migrated when the app is idle; daily times and arbitrary
custom intervals are preserved. Calendar jobs missed during sleep run on wake;
scheduled backups still require AC power and never overlap another backup.
On launch, the app refreshes an existing schedule's macOS registration so an app
update cannot leave a listed job pointing at an obsolete code identity. The refresh
waits for an idle, connected destination, preserves custom settings and never enables
a schedule that was switched off in the app.

To open the menu-bar app automatically when you sign in, choose **Avvia al login**
in the app's panel, then press **Attiva avvio al login** in its dedicated window.
The app registers itself with macOS; you do not need to add it manually in System Settings.
This uses macOS Login Items, not the backup schedule, and is never enabled automatically.
If macOS needs additional approval, **Da consentire** shows the steps in that same window;
only then does **Apri Elementi login** open System Settings. The guide remains available,
and returning to the app or pressing **Ricontrolla** reads the real system state.
**Attivo** is shown only after macOS confirms it. Pending requests can be cancelled.
Disabling login startup in the window does not stop the app or disable scheduled backups.
If macOS cannot recognize the login registration, **Da configurare** keeps
**Riprova attivazione** available instead of asking you to reopen an already installed app.
The retry requests registration only when selected; any native error stays visible, and
the app never presents a failed lookup as disabled or active.

The installed menu-bar app maintains an unencrypted recovery copy of itself at the
physical disk root, separately from backup jobs and only while idle. A stalled refresh
does not keep a completed scheduled job or its destination locks occupied. Copy commands
have a 60-second deadline; filesystem metadata and renames do not have a hard deadline.
CLI-only backups retain the app inside their environment snapshot but do not refresh
the physical-root copy.

During discovery the menu shows the number of files processed and **Totale in calcolo**,
without inventing a percentage or countdown. Once the scan finishes, copy progress
uses the known total and file throughput (including hard links); **Verifica finale**
replaces the copy estimate while Git, databases and environment information are saved.
Restore undo data (`~/.rustybackup-pre-restore`) is always excluded, including when
an older configuration still lists it as a source. Deleting a configured file or folder
does not make an otherwise successful backup incomplete: missing sources are recorded
and included again automatically if recreated. Deleted files remain recoverable from
retained older snapshots. Unreadable sources, disconnected source disks, no remaining
sources and unexpectedly large drops in file counts still make a snapshot incomplete;
the large-drop protection also pauses snapshot cleanup.
Regenerable local CI queues and GitHub Actions runner diagnostics, temporary files,
downloaded tools and action copies are excluded before scanning their contents.
This includes `.roberdan-os/locks/heavy-queue` tickets, which disappear as jobs finish.
Scanner pacing reads the current power source for each walk, rather than retaining
a battery delay for the menu-bar app's entire lifetime.
Starting or retrying a backup reads the current saved configuration without rewriting
the source list; only confirming the folder picker changes that selection.
Every new file or subfolder inside a configured source is included automatically on
the next backup, without a per-file confirmation. Normal deletions before the run are
reflected in the new snapshot and never undone on the Mac; only an explicit restore
puts deleted content back. Cache and safety exclusions continue to apply.

---

## What Gets Backed Up

The app auto-discovers installed tools on first launch. You confirm what to include via a SwiftUI tree with collapsible categories and tri-state checkboxes.

| Category | Auto-discovered paths |
|----------|-----------------------|
| **Shell** | `.zshrc`, `.bashrc`, `.bash_profile`, `.config/fish/` |
| **Git** | `.gitconfig`, `.gitignore_global`, `.gitmessage` |
| **SSH** | `.ssh/config`, `.ssh/known_hosts` *(NOT private keys — by design)* |
| **Terminal** | Ghostty, Warp, iTerm2, Alacritty, kitty, tmux, zellij |
| **Editor** | Neovim, Vim, Emacs, VS Code, Cursor, Zed, Sublime Text |
| **Dev Tools** | starship, direnv, mise/asdf, Cargo config, Brewfile |
| **AI Tools** | Claude CLI settings, Ollama config |
| **Cloud/Auth** | Tailscale, 1Password CLI config |
| **macOS** | Dock prefs, Finder prefs, keyboard shortcuts |
| **App Configs** | Every hidden folder in your home (`~/.codex`, `~/.docker`, `~/.terraform.d`, …) that holds configuration rather than data |
| **Repos** | `~/GitHub`, `~/Developer`, `~/Projects` — or any custom path |
| **Custom** | Any file or folder you add via the `+` button |

### Applications: copies and coverage

Every backup discovers newly installed apps without changing the configured folder list.
Portable `.app` bundles are saved under `_rustymacbackup/applications/`, separately from
ordinary files. Copies preserve executable permissions, internal framework links, signatures
and macOS quarantine protection. Unchanged files are hard-linked only to older snapshots,
never to the live app; same-size changes are checked by content.

**Ripristina… → Nuovo Mac → Applicazioni dal backup** lists each app's saved version,
copy state and recognized local-data coverage. Select the copies to restore; existing or
running apps are left alone. Nothing is launched, no administrator permission is requested,
and an unwritable destination is reported. **Annulla** moves unchanged restored apps into
the preserved-copies folder, rather than deleting them; changed or running apps stay put.

An app copy is **not a promise that all its data or dependencies were saved**:

- Ordinary `~/Library/Preferences/<bundle-id>.plist` and matching
  `~/Library/Application Support/` folders require explicit selection in **Scegli dati**.
  Additional app-data choices start off; known-tool settings keep their existing picker
  entries and choices. Configured exclusions still apply. Unknown locations are not guessed.
  The menu asks only for what the picker can still offer: data of excluded apps (this app,
  macOS apps, your own exclusions) and excluded or unreadable data are never counted.
- Protected containers, Keychain, login services, system components, accounts, licences and
  macOS permissions are not transferred by copying an app. Sign-in, activation, a compatible
  macOS version or the original installer may still be necessary.
- App Store apps, system helpers and bundles linked to external dependencies need a reinstall;
  the catalog explains why. **Programmi** retains known reinstall options. A copied Homebrew
  cask is not downloaded twice, but copying its bundle does **not** recreate Homebrew's
  registration or update management.
- A launcher whose main executable is a link to a program installed elsewhere (Claude Code's
  URL handler) is listed as *non autonoma, ricreata dalla sua app*: there is nothing to copy,
  so it is neither saved nor an error. Signature checks of ordinary apps are unchanged: a
  broken signature still stops the snapshot from being complete.
- A failed promised copy makes the snapshot incomplete; an explicitly listed installer-only
  app does not. A complete snapshot can therefore still require manual installers and
  unselected data. This is not a clone of macOS.

Set `[applications] capture = false` to keep inventories only, or use
`exclude_bundle_ids` to exclude particular apps. The first backup with app capture enabled
needs space for their full contents. Older snapshots keep their existing reinstall behavior.

### Configuration, Not Data

Hidden folders in your home directory are picked up automatically, so a tool you install
tomorrow is backed up without editing any list. What is *not* configuration is filtered out
in two passes:

1. **By name** — package registries and downloaded runtimes (`.npm`, `.cargo/registry`,
   `.rustup`, `.nuget`), model stores (`.ollama`, `.lmstudio`), caches, logs, browser
   profiles, `node_modules`, timestamped `.bak-*` copies.
2. **By size** — a folder over 200 MB once the exclusions are applied is data, not
   configuration. The scan opens it, finds the oversized part inside, and adds *that* to the
   exclusion list while still backing up the folder itself.

Folders that hold credentials (`.ssh`, `.gnupg`, `.aws`, `.azure`, `.docker`, `.npmrc`) are
detected but left **off by default** — you opt into them explicitly, exactly as before.

### What It Will Never Touch, and why

Nothing here is lost data: each exclusion is either rebuilt better than copied, already
somewhere else, or dangerous to put back on another Mac.

| Path | Why it is not copied | How you get it back on a new Mac |
|---|---|---|
| `~/Library/Mail`, `~/Library/Messages`, `~/Library/Safari` | Reading them needs Full Disk Access (often blocked on company Macs) and they live on a server anyway | Sign in: Exchange/IMAP, iCloud Messages, Safari sync |
| `~/Library/Caches` | Rebuilt by each app | Nothing to do |
| `/System`, `/Library`, `/etc`, `/usr`, `/private` | macOS itself: copied from another Mac or macOS version they can stop it from starting | Comes with macOS |
| `/Applications` as an ordinary source | Never copied wholesale or offered in the folder picker | The separate application pipeline saves portable bundles; installer-only apps remain explicit |
| `/opt` (Homebrew) | Package-manager files and dependencies are not portable configuration | *Nuovo Mac → Programmi* reinstalls listed packages |
| `~/Library/Containers` | Sandboxed apps' private data, protected by macOS; most of it syncs through iCloud | Signing in to the app (the only gap: apps keeping data only locally) |
| `~/Library/CloudStorage` (OneDrive, Dropbox, …) | Already in the cloud; copying it can make the sync client re-upload, and company DLP may block it | Sign in to the provider. Config-only opt-in under `[protection]` |

No Full Disk Access required. No TCC prompts. No system file access.

### Encrypted backups (4.1)

Backups are encrypted by the app, whatever the disk: snapshots live inside an encrypted APFS
disk image (`MacBackup4Dev.sparsebundle`, AES-256) on the backup disk. The image only takes
the space of its content and keeps hard links, so snapshots work exactly as on a plain disk.

- **Your password**, chosen by you (at least 10 characters: a phrase you remember is fine).
  It stays in this Mac's login Keychain, so scheduled backups open the image by themselves;
  on a new Mac you type it once. Without it the backups cannot be opened: keep it somewhere
  outside the Mac (e.g. Apple Passwords).
- **Credentials included:** with the backup encrypted, SSH keys, `gh` and other tokens are
  offered too (one checkbox each), so a new Mac is usable straight away.
- **Existing setups:** the menu shows *Backup non cifrati → Cifra*. The first encrypted backup
  is a full one; the old unencrypted snapshots stay where they are until you delete them.
- **Eject** closes the image before ejecting the disk. **Pulled out without ejecting?** The
  store is checked (and repaired if needed) when it is opened again; nothing is written into
  it until it passes. Completed snapshots are never at risk (APFS never overwrites them in place).
- **Space:** the image grows with its content; when old snapshots are deleted, the app gives
  the space back to the disk by compacting the image when nothing is running.
- The Keychain item is read through `/usr/bin/security` (trusted in its access list): the app
  is ad-hoc signed, and reading it directly would make macOS ask for the Keychain password
  after every update — and block the scheduled backup.

### Another disk or a NAS (4.4)

*Disco o NAS* in the menu (or the disk name at the top right) opens **Disco di backup**:

- **NAS on the network are found by themselves** (UniFi UNAS, Synology, other Macs sharing
  files: anything announcing SMB with Bonjour); a name or address can also be typed.
  *Collega…* opens macOS's own window: NAS user name and password, then the list of its shared
  folders. Tick *Ricorda la password nel Portachiavi*: scheduled backups connect without a window.
- **Move the backups** to the chosen disk or NAS shared folder: *Porta qui tutti i backup*
  copies the encrypted image with all its history (resumable if interrupted, checked before the
  switch, backups held meanwhile), *Usa i backup che ci sono già* adopts an image already there,
  *Inizia qui da capo* starts an empty one with the same password. The old disk is never touched.
- **On a NAS** the backup still lives in the encrypted sparsebundle (hard links work inside it,
  as with Time Machine on a network). The app connects the shared folder for each backup, then
  closes the image and disconnects it; a restore connects it on demand. Away from home the
  scheduled backup is skipped quietly (no error) and runs again on the home network.
- The password never passes through the app: macOS keeps it and hands it to its own network
  authentication; nothing goes in command arguments.

### Public websites ("Siti web")

Optional, off until you add a site. It keeps a full, read-only copy of a public website, with enough
structure for a person or an AI agent to rebuild a page, a section or all of it later, even if the
original is gone. Works on any site; Squarespace sites give richer data.

**How it reads a site.** Only `GET` and `HEAD`, only public pages: no login, no cookies, no forms, never
`/config` or `/api`. One request at a time, about one per second (never more than two), `robots.txt`
respected, long waits when the site asks for them. Other hosts are asked only for the fonts the site's own
CSS names and for the covers of its videos. Copies run in a process of their own: they never delay,
block or fail a Mac backup. After its first complete copy a site is saved by the Mac backup like any
folder: history, encryption and NAS come with it.

**What a public copy cannot have:** panel settings, hand-written CSS, which field a script was put in,
drafts, password-protected pages, most block settings, who receives the forms, form responses, domains
and permissions. The app says so and never calls the copy complete for them.

| Command | Description |
|---------|-------------|
| `website add <url> [--name NAME]` | Add a site; nobody is contacted |
| `website list` / `website remove NAME [--delete-archive --yes]` | Configured sites / remove one; the copy stays unless asked |
| `website backup [NAME] [--resume \| --restart] [--rate N] [--only PATH] [--max-pages N] [--no-screenshots]` | Copy now; an interrupted copy goes on |
| `website status [NAME]` / `website verify [NAME] [--snapshot S]` | Last copy and warnings / check every file against the list |
| `website accept-drop NAME` | Accept a copy with many fewer pages |
| `website diff NAME --from S --to S` | Pages changed between two snapshots |
| `website schedule on\|off\|show` | Automatic copies, on wall power only |
| `website import-panel <folder> --site NAME [--confirm-unencrypted]` | Add panel settings collected by hand |
| `website export [NAME] [--page PATH \| --section PATH \| --all] [--snapshot S] [--wxr] --to DIR` | Folder to rebuild from |
| `website preview [NAME] [--snapshot S]` | Browse the copy offline; Ctrl-C closes it |

**Panel kit.** What only the control panel has can be collected by hand in a folder and imported. Every
part is optional; each one is shown as captured, partial, missing or older than 90 days:

```
panel-kit/
  manifest.json        date and state of each section
  site-settings.json   language, time zone, SEO, social, cookies
  design/              custom CSS, styles, screenshots
  code-injection/      header, footer, per page
  pages/               per-page settings, hidden and draft pages
  forms.json           fields, storage, notification address; no responses
  redirects.txt        URL mappings
  domains.json         domains and DNS records
  integrations.json    connected services, names only
  exports/             official exports, e.g. XML
```

Passwords, tokens and keys are taken out and listed in `REENTER.md`; form responses are refused. The
search is automatic and can miss something, above all in pictures: look at the kit yourself. An
unencrypted Mac backup needs an explicit yes.

**Rebuild export.** `website export`, or *Esporta per ricostruire…*, writes a self-contained folder and
never contacts the site. It never writes over an existing folder.

- `REBUILD.md`: in which order to rebuild, with checkpoints; nothing is published without a person's yes.
- `GAPS.md`: everything the copy does not know. Nothing is guessed.
- `site.json`: public settings, menus, redirects, code found, pages and files.
- `pages/<name>/`: the page as data (with the measures of every block at 1440 and 390 points), HTML (without
  scripts), Markdown, screenshots (JPEG), `page.css` with only the rules this page uses, and `acceptance.json`, what
  the rebuilt page must have.
- `assets/`: only the files those pages use, with readable names. `panel/`: the imported settings, if any;
  do not publish it.
- `--wxr` adds `wordpress-EXPERIMENTAL.xml`, the blog posts as WordPress drafts. **Experimental.**

**Preview.** `website preview`, or *Anteprima*, serves the copy on `127.0.0.1` only. No script runs, not
even the site's own, so menus and galleries driven by scripts stay still. A link to another site leaves
the copy.

**Limits.** Content drawn by scripts or served by others (videos, maps, donation widgets) is recorded as
an address, not saved. Screenshots are taken with the network blocked and may miss it too;
they stop at 16,000 pixels of height. Fonts and
pictures may have licences of their own: check them before using them elsewhere.

### Compression

New copies in the encrypted store are compressed by the file system itself, like
`ditto --hfsCompression`: they take less space and still open as normal files, with the same size,
date and contents. A restore gives back ordinary files. If a file cannot be compressed, it is copied as usual.

- On by default for encrypted backups. `[performance] compress = false` turns it off;
  `compress = true` also turns it on for a plain APFS disk. ExFAT disks are never compressed.
- Only new and changed files over 8 KB; photos, videos and archives are left as they are.
- It saves traffic to a NAS too: files are compressed while they are read, so only the compressed data is
  written. The original is only read; if it changes meanwhile, the usual copy is made.
- `measure-compression <folder>` shows what it would gain on your files. Design and measurements:
  [docs/COMPRESSION.md](docs/COMPRESSION.md).

### Performance measurements

Every backup records how long each phase took (preparation, NAS connection, opening the store, scan,
copy, git, coverage, databases, applications, closing…) in its manifest, in `status.json` and in the
log. Time the Mac spends asleep is not counted.

```bash
MacBackup4Dev perf            # the last 10 complete backups, one row each
MacBackup4Dev perf --last 30
```

Each row shows the destination, files, data copied, MB/s, the share of the copy work spent on files
to compress (reading and writing included)
and the seconds of every phase. Older backups show `-` where nothing was measured. Closing the store
happens after its last write, so the next backup records it.

### A new Mac with another user name

Configuration files often contain the old home written in full (`/Users/olduser/...`:
LaunchAgents, shell files, tool configs). On restore, text files and property lists get the old
home replaced by the new one (only whole path components); binary files are copied as they are.
Snapshots record their home since 4.1; for older ones it is inferred from their LaunchAgents
and shell files.

---

## Installation

**From the pkg installer (recommended):** download `MacBackup4Dev-<version>-arm64.pkg` from
[Releases](https://github.com/Roberdan/MacBackup4Dev/releases) and open it. The build is
ad-hoc signed: if macOS says the developer cannot be verified, right-click the file → Open.
Install once: from 3.2 the app updates itself (see [Auto-Update](#auto-update)).

**From source:**

```bash
git clone https://github.com/Roberdan/MacBackup4Dev.git
cd MacBackup4Dev
./install.sh        # builds with swiftc + installs to /Applications
```

Requires macOS 14+ and Xcode (found automatically wherever it is installed, e.g.
`/Applications/Dev/Xcode.app`): the Command Line Tools alone lack the SwiftUI macro plugin.

---

## Quick Start (CLI)

```bash
# Convenience alias
alias mb4d='/Applications/MacBackup4Dev.app/Contents/MacOS/MacBackup4Dev'

# First-time setup: discovers configs, picks destination disk
mb4d init

# See what configs are detected on this Mac
mb4d discover

# Run a backup now
mb4d backup

# Check live status + last result
mb4d status

# List snapshots
mb4d list
```

## CLI Reference

| Command | Description |
|---------|-------------|
| `discover` | Show all detected dev tool configs |
| `init` | Interactive setup: discover + pick disk |
| `backup` | Run backup now; prints *Backup completo* or *Backup INCOMPLETO* with reasons |
| `backup --accept-cleanup LAST_COMPLETE --expected-files COUNT --yes` | Accept an intentional cleanup for this manual run only; preserve all other completeness checks |
| `stop` | Cancel a running backup |
| `status` | Live status, last result, folder list |
| `list` | List snapshots on disk |
| `snapshots` | Snapshots with their state: completo / INCOMPLETO / non verificato |
| `perf [--last N]` | Time of each phase of the last complete backups |
| `measure-compression <folder> [--to <dir>] [--max-mb N]` | Space and time of compressing copies of a folder (the folder is only read) |
| `coverage [--days N]` | Active folders and databases that the backup does not save |
| `versions <file>` | Every distinct version of one file across snapshots |
| `find <text> [--snapshot S]` | Search files in a snapshot |
| `topics` | Restorable topics (Warp, Terminale e shell, Claude Code, …) |
| `restore-topic <name> [--snapshot S] [--yes]` | Restore a topic (preview without `--yes`) |
| `restore-file <file> [--snapshot S] [--to <dir>] [--yes]` | Restore one file or folder (preview without `--yes`) |
| `undo [dir] [--file <file>]` | Undo the last restore, or one file of it |
| `new-mac` | New Mac: checks, then the phases in order with what is done |
| `new-mac --stage <id>[,id] [--yes]` | Run one phase (preview without `--yes`) |
| `new-mac --stage programmi --packages brew:jq,cask:warp --yes` | Reinstall chosen programs (`--all-packages`: all missing ones) |
| `new-mac --stage app --apps system:Shoji.app --yes` | Restore selected saved app copies (`--all-apps`: all missing saved apps); omit `--yes` for preview |
| `scan` | What the first-launch setup finds on this Mac |
| `new-mac --stage servizi --agents <label> --yes` | Turn on one service, watched; moved aside if it fails |
| `new-mac --undo <id>` / `--undo servizio:<label>` | Undo a phase / turn a service off |
| `prune [--dry-run \| --yes]` | Preview retention-policy cleanup; `--yes` deletes |
| `prune --older-than 7d\|14d\|1m\|6m\|1y [--dry-run \| --yes [--in-app]]` | Preview/delete snapshots older than 7 or 14 days, 1 month, 6 months or 1 year |
| `restore <snapshot> [path] --to <dest>` | Legacy whole-path restore |
| `config show\|add\|remove\|edit` | Manage backed-up paths |
| `schedule on\|off\|interval <min>\|daily <hour>` | Manage LaunchAgent schedule |
| `errors [--all]` | Show categorised backup errors |
| `measure-menu` | Debug: open the real popover and check it fits its content |
| `render-menu <dir>` | Debug: draw the popover content in its main states to PNG |
| `render-onboarding <dir>` / `render-restore <backup> <dir>` | Debug: save the first-launch and Nuovo Mac windows as PNG |
| `--version` | Print version |

### After an intentional large cleanup

A drop below 30% of the last complete backup's file count normally keeps the new backup
incomplete. After checking that the deletions were intentional, use `snapshots` to identify
the last complete backup and the remaining file count in the recent incomplete attempt,
then run `backup --accept-cleanup LAST_COMPLETE --expected-files COUNT --yes`.
The named baseline must still be the latest complete backup. A further drop below 70% of
the expected count is refused; copy, scan, git, database and application errors still make
the result incomplete. Confirmation applies only to this invocation, not scheduled backups.
The new manifest records it and protects both itself and the pre-cleanup backup from
retention for 30 days. Existing manifests are not relabelled.

---

## Configuration, Not Data

Hidden folders in your home directory are picked up automatically, so a tool you install
tomorrow is backed up without editing any list. What is *not* configuration is filtered out
in two passes:

1. **By name** — package registries and downloaded runtimes (`.npm`, `.cargo/registry`,
   `.rustup`, `.nuget`), model stores (`.ollama`, `.lmstudio`), caches, logs, browser
   profiles, `node_modules`, timestamped `.bak-*` copies.
2. **By size** — a folder over 200 MB once the exclusions are applied is data, not
   configuration. The scan opens it, finds the oversized part inside, and adds *that* to the
   exclusion list while still backing up the folder itself.

Folders that hold credentials (`.ssh`, `.gnupg`, `.aws`, `.azure`, `.docker`, `.npmrc`) are
detected but left **off by default** — you opt into them explicitly, exactly as before.

### What It Will Never Touch

These paths are hardcoded as forbidden and enforced at both the UI and engine level —
including the "Aggiungi percorso" picker, which now rejects them on add instead of
listing them as if they were backupable. The dedicated application pipeline reads portable
bundles separately; it does not allow `/Applications` as an ordinary file source:

```
~/Library/Mail         ~/Library/Messages      ~/Library/Safari
~/Library/Containers   ~/Library/Caches
/Library   /System   /etc   /Applications   /usr   /opt   /private
```

`~/Library/CloudStorage` (OneDrive, Dropbox, Google Drive, …) is forbidden by the same
rule but for a different reason: not a daemon-crash risk, a *provider* one (a sync client
re-uploading a local copy, a company's DLP policy blocking the copy). See `[protection]`
below for the config-only opt-in.

No Full Disk Access required. No TCC prompts. No system file access.

---

## Installation

**From the pkg installer (recommended):** download `MacBackup4Dev-<version>-arm64.pkg` from
[Releases](https://github.com/Roberdan/MacBackup4Dev/releases) and open it. The build is
ad-hoc signed: if macOS says the developer cannot be verified, right-click the file → Open.
Install once: from 3.2 the app updates itself (see [Auto-Update](#auto-update)).

**From source:**

```bash
git clone https://github.com/Roberdan/MacBackup4Dev.git
cd MacBackup4Dev
./install.sh        # builds with swiftc + installs to /Applications
```

Requires macOS 14+ and Xcode (found automatically wherever it is installed, e.g.
`/Applications/Dev/Xcode.app`): the Command Line Tools alone lack the SwiftUI macro plugin.

---

## Quick Start (CLI)

```bash
# Convenience alias
alias mb4d='/Applications/MacBackup4Dev.app/Contents/MacOS/MacBackup4Dev'

# First-time setup: discovers configs, picks destination disk
mb4d init

# See what configs are detected on this Mac
mb4d discover

# Run a backup now
mb4d backup

# Check live status + last result
mb4d status

# List snapshots
mb4d list
```

## CLI Reference

| Command | Description |
|---------|-------------|
| `discover` | Show all detected dev tool configs |
| `init` | Interactive setup: discover + pick disk |
| `backup` | Run backup now (foreground, with progress) |
| `stop` | Cancel a running backup |
| `status` | Live status, last result, folder list |
| `list` | List snapshots on disk |
| `prune [--dry-run \| --yes]` | Preview retention-policy cleanup; `--yes` deletes |
| `prune --older-than 7d\|14d\|1m\|6m\|1y [--dry-run \| --yes [--in-app]]` | Preview/delete snapshots older than 7 or 14 days, 1 month, 6 months or 1 year |
| `restore <snapshot> [path] --to <dest>` | Restore files from a snapshot |
| `config show\|add\|remove\|edit` | Manage backed-up paths |
| `schedule on\|off\|interval <min>\|daily <hour>` | Manage LaunchAgent schedule |
| `errors [--all]` | Show categorised backup errors |
| `--version` | Print version |

---

## Configuration

### Freeing backup disk space

In the menu-bar app, choose **Libera spazio…**, then **1 settimana**, **2 settimane**,
**1 mese**, **6 mesi** or **1 anno**. The preview shows the destination, current free space,
cutoff date and number of snapshots. Nothing is deleted until you confirm **Elimina backup**;
**Annulla** keeps everything. This is a one-time cleanup, not a change to your scheduled
retention policy. The most recent snapshot and the three newest complete ones are always kept.

**Space limit (4.6).** *Libera spazio → Limite di spazio…* sets the most space the backups may
use, like a surveillance recorder: after each backup, if they use more, the oldest snapshots are
removed (in the background, as above) until they are 10% under the limit. The last N days
(default 7) and the 3 newest complete snapshots are never removed; if the limit cannot be met
without them you get a notification instead. The window shows the space used, one full copy, the
growth per day (files copied plus database copies, from the snapshots' manifests) and how many
days of history fit the chosen limit. `mb4d space [--limit GB]` prints the same figures.
On a NAS the limit is what keeps the backups inside the space you give them.

Deleting a snapshot of millions of hard-linked files takes long (about 17 minutes each on a USB
disk), so since 4.5 the cleanup is a job that runs in the background:
- the menu shows how many snapshots are done, the estimated time left and the space freed so far;
- **Pausa** / **Riprendi**, and **Annulla il resto** (the snapshot being removed is finished,
  the others are kept);
- it steps aside while a backup runs, stops before **Espelli disco**, and resumes by itself
  after the backup, when the disk is connected again or after a restart;
- files are deleted four at a time (measured 2.4x faster than one at a time).

The same operation is available from the CLI:

```bash
mb4d prune --older-than 6m           # preview only
mb4d prune --older-than 6m --yes     # permanently delete after reviewing
mb4d prune --older-than 7d          # preserve the last seven days, preview only
mb4d prune --older-than 7d --yes --in-app   # hand it to the menu app (progress, pause)
```

`prune --yes` uses the same resumable job: Ctrl-C stops it between two files and the app
goes on with it.

Add `--snapshot NAME` (repeatable) to select specific age-qualified snapshots.
Recent, protected or unknown names refuse the whole operation; omitting the age also fails.

Age refers to the snapshot date, not the modification dates of files inside it.
Month/year periods use calendar months; `7d` preserves the preceding 168 hours.
Snapshots exactly on the cutoff are retained.
Cleanup only removes complete, timestamp-named snapshot directories in the configured
destination, never source files, in-progress backups, symbolic links or unrelated folders.
Backup, restore and cleanup share a destination lock to prevent concurrent deletion.
Failures are reported rather than counted as successful removals. If a removal is interrupted,
its remaining files stay in a hidden `.deleting-*` directory, not a restorable snapshot;
the error includes that path for recovery. This operation does not empty those remnants.

**Space freed is not the sum of snapshot sizes:** unchanged files are hard-linked.
Their space is recovered only after the last snapshot referencing them is removed.
Cache data already in retained snapshots is left intact; exclusions apply to future backups.

### Cache and temporary-file exclusions

Known regenerable caches and temporary files are **always excluded**, including for old
configurations with an empty `[exclude]` list and explicitly selected source files/folders.
These include `node_modules`, `.next`, `.nuxt`, `.svelte-kit`, `.cache`, `.parcel-cache`,
`.turbo`, `.npm`, `.pnpm-store`, `.yarn/cache`, `.yarn/unplugged`, Python bytecode and
test/type-checker caches, `.venv`, `.tox`, `.nox`, Swift `.build`/`DerivedData`,
Rust `target/debug` and `target/release`, Android `build/intermediates`, Gradle runtime
caches, macOS cache folders, `.roberdan-os/locks/heavy-queue`, `*.tmp`, `*.temp`,
editor swap/backup files.
Multi-component exclusions work inside nested repositories too.

Your configured exclusions are added to this mandatory set. The mandatory rules do not
exclude source files merely because their names contain "cache" or "temp", nor do they
exclude `.env`, dependency lockfiles, databases, `.jsonl`, or Git history by themselves.
Existing configured/default exclusions still apply (including broader data/Git exclusions).
Generic folders named `tmp` or `temp` are *not* excluded automatically, because outside
repositories they can hold real work; add them to `[exclude]` if they are disposable.
Custom cache locations need an explicit pattern: the app cannot infer every tool's temporary
files, and deliberately does not apply all `.gitignore` rules, which may hide valuable local data.

### Configuration file

Config lives at `~/.config/macbackup4dev/config.toml` and is created by the first-launch setup (or `MacBackup4Dev init`). You can also edit it directly.

```toml
[source]
paths = [
    "~/.zshrc",
    "~/.gitconfig",
    "~/.ssh/config",          # known_hosts only — private keys excluded
    "~/.config/ghostty",
    "~/.config/nvim",
    "~/.config/starship.toml",
    "~/GitHub",               # entire GitHub folder, incremental
]

[destination]
path = "/Volumes/BackupDisk/MacBackup4Dev"

[exclude]
patterns = [
    "node_modules", ".git/objects", "*.tmp",
    ".DS_Store", "Caches", "Cache", "__pycache__",
]

[retention]
hourly  = 24    # keep last 24 hourly snapshots
daily   = 30    # keep last 30 daily snapshots
weekly  = 52    # keep last 52 weekly snapshots
monthly = 0     # keep forever

[applications]
capture = true
exclude_bundle_ids = []

[protection]
include_rights_managed_files = false
include_cloud_storage = false

[performance]
compress = true   # optional; default: on for encrypted backups, off for plain disks
```

### CloudStorage opt-in (OneDrive, Dropbox, Google Drive, …)

`~/Library/CloudStorage` is excluded by default (see above). Setting
`[protection] include_cloud_storage = true` in `config.toml` lifts the exclusion for
that one path — it does **not** weaken any of the other forbidden paths. There is
**no UI checkbox for this on purpose**: unlike Rights Management (worst case, a file is
skipped), touching a cloud-provider folder from a backup tool is one accidental click
away from that provider's sync client behaving unpredictably. Edit the config file
directly if you need it.

### Rights Management protection (managed documents)

Recognized Rights Management protected files are **excluded by default**, regardless of
destination. This is not an Office-format exclusion: ordinary Office files, PDFs, images
and text remain included. A sensitivity label alone is not proof of encryption/protection.

- **Separate opt-in.** In the backup source selector, enable **Includi file protetti
  (Rights Management)**.
  **Tutti** / **Nessuno** and folder selections never change this switch. **Avvia Backup**
  saves it for subsequent manual, CLI and scheduled runs; **Annulla** discards the edit.
  Alternatively, set `[protection] include_rights_managed_files = true`. This permits normal copy attempts,
  not a bypass of company protections: authorization dialogs or blocked copies can return.
- **Exclusion before any copy or hard link.** Explicitly selected protected files are excluded
  too. New snapshots omit them even if an older snapshot contains them. Existing snapshots
  are not modified by this preference (normal retention still applies).
- **A skip is never silent.** Skipped files are counted in `status.json` (`files_skipped`) and
  reported in `errors.json` under `rights_managed_skipped` (up to 50 example paths).
  Malformed inspection metadata is skipped separately under
  `protection_inspection_failed`, with the reason in the log, not claimed as rights protection.
  Ordinary permission, missing-file and I/O errors retain their normal actionable categories.

Detection runs locally, without launching a document viewer, authenticating, decrypting,
changing labels or uploading data:

- Microsoft protected containers: `.pfile`, `.ppdf`, `.ptxt`, `.pxml`, protected image
  extensions and `.rpmsg` (case-insensitive).
- Compound-file directory metadata: `DRMEncryptedTransform` / `DRMEncryptedDataSpace`
  from [MS-OFFCRYPTO IRMDS](https://learn.microsoft.com/en-us/openspecs/office_file_formats/ms-offcrypto/dc6708bb-e852-44b1-acba-f74614155191).
  The directory allocation chain is followed even when fragmented; password-only Office
  encryption is not treated as Rights Management.
- PDF `MicrosoftIRMServices` security-handler names and the legacy
  `MicrosoftIRMServices Protected PDF.pdf` attachment name. PDFs are scanned in bounded-memory
  chunks, including metadata in the middle; larger PDFs require an additional read pass.

**Limits:** this is a format-marker detector, not the Microsoft MIP SDK or an exhaustive
rights-policy evaluator. Unknown/vendor-specific protection, renamed generic containers,
compressed PDF metadata and protected attachments inside arbitrary archives can be missed.
Detected markers indicate protection, not license validity. Files changing during a backup
can also invalidate inspection. See Microsoft's
[supported formats](https://learn.microsoft.com/en-us/information-protection/develop/concept-supported-filetypes).

**Endpoint DLP is different:** a company may block copies of *unprotected, unlabeled*
documents. Such a policy is not stored as Rights Management protection in the file; this
filter cannot predict it or guarantee that every company dialog disappears. Full Disk Access
does not override it. The previous `skip_unlabeled_office` / `skip_when_label_unknown` flags
are retired; older configs adopt the new protection-only default when the new key is absent.

**It is easy to blame the wrong folder here.** `~/Library/CloudStorage` (OneDrive included)
is always excluded (see "What It Will Never Touch" above), so it is never the source of an
endpoint-DLP prompt during a backup. The real, repeatable source: an **ordinary Git repo
that is a configured backup source and happens to contain unlabeled company Office files**
(e.g. a `.pptx`/`.xlsx`/`.docx` committed into a corporate repo's docs/archive folder). The
backup engine genuinely reads/copies those — that is a real "copying an unlabeled office
file" event, not a false positive. Confirmed 2026-09-27: `~/GitHub/FDE_Update/zzArchive/`
had four such files. Fix at the source, not in this tool: apply a sensitivity label to the
file (even the unencrypted default label clears it), or add an `exclude.patterns` entry for
that specific file/folder if it doesn't need to be in the backup at all.

---

## Safety net (3.0)

- **Verified snapshots**: `_rustymacbackup/manifest.json` in every snapshot says whether it is
  complete. Incomplete ones are never the restore default and never count as "protected".
- **Unpublished commits**: a `git bundle` per repository with only the commits not on a remote.
- **Databases**: list them in config; each run saves a consistent full SQLite copy or
  PostgreSQL logical archive, independently of file hard-link reuse.

```toml
[databases]
sqlite = ["~/GitHub/MyApp/runtime/history.db"]
postgres = ["my_app_db"]
postgres_cluster_incremental = false

[coverage]
auto_include = true             # discover and include safe new items before each backup
ignore = ["~/Scratch"]          # never auto-add or suggest this folder

[topics]
"My project" = ["~/GitHub/my-project", "~/.config/my-project"]
```

- **Automatic coverage**: before both manual and scheduled backups, new safe tool settings,
  active folders and projects are included and saved in the configuration without a prompt.
  New project SQLite data gets a consistent copy in that same run. Portable applications
  are already discovered on every backup. PostgreSQL and sensitive application data remain
  explicit choices; credentials, private agent data, cloud folders and temporary worktrees
  are never newly selected. Ignored paths, exclusions and unchecked picker items win.
  Set `auto_include = false` to retain a fully manual source list. Choosing some projects in
  **Scegli cartelle** never rejects the folder that holds them: only what stays unchecked is
  remembered, so a new project created later under the same folder is still added.
  The menu says what happened: after every backup **Aggiunte da sole: N**, and, read-only,
  **Entreranno al prossimo backup** with what the next one will add (the same rule decides
  both and nothing is saved until a backup runs). Neither the menu nor the preparation before
  a backup walks the folders you already save (that took minutes before each backup): the
  backup's own check does it once, right before it saves the databases, and a database created
  in a saved folder since the last backup is saved by that same backup and counted in
  **Aggiunte da sole**; the next backup writes it into the configuration. New folders and the
  databases inside them are added right away. `MacBackup4Dev coverage` lists the same items.
- **Coverage audit**: remaining unprotected items are shown in the menu.
- **Temporary worktrees**: linked checkouts and `worktrees` / `.worktrees` containers are
  excluded even with an older config. Saved copies of checkouts are recognised by their `.git`
  marker (a file starting with `gitdir:`) wherever they sit in a snapshot, and removed only
  when their exact live source is absent, their main repository can still be verified under
  your home folder, on the same Mac and while holding the destination lock. Snapshots made
  before 4.3.0 are searched once, a little at a time (at most 30 s per backup, at low disk
  priority, resumed where it stopped) and the result is remembered in their manifest; later
  snapshots cannot contain such copies. Each removal is
  recorded in that snapshot's manifest with its path, size, date and reason. Main
  repositories, live checkouts and uncertain cases are untouched. A saved copy that holds
  files git ignores which are not caches (exports, local helpers: in no commit, possibly the
  only copy) is never removed; it is listed by `MacBackup4Dev cleanup-worktrees` and noted in
  the manifest, and so is a copy git cannot examine. `MacBackup4Dev
  cleanup-worktrees` searches every old snapshot again now.
  A cleanup failure is logged and retried on a later backup; it does not stop protection.
- **Retention**: the 3 newest complete snapshots are never deleted; nothing is pruned while the
  Mac looks new or emptied.

### PostgreSQL native incrementals

This mode is **off by default**. It uses existing PostgreSQL 17+ tools to save changed blocks,
not another full logical export every hour. It does not remove the ordinary file scan or
promise a particular backup duration.

```toml
[databases]
postgres = ["postgres", "my_app_db"] # exactly ALL non-template databases on this server
postgres_cluster_incremental = true
```

A physical backup includes the **whole cluster**, including template databases and role
password hashes. Use an encrypted backup disk. An unlisted database, unlogged table,
custom tablespace, standby server, missing permissions or disabled `summarize_wal` makes
the snapshot incomplete. The app checks before and after capture and **never changes
server settings or installs PostgreSQL**. Enable WAL summaries separately only after
approving that server change. Client tools must match the server's major version.

Each snapshot contains its full input chain under `_rustymacbackup/databases/postgres-native/`.
Older inputs are regular-file hard links, so pruning an older snapshot cannot remove an input
needed by a retained one. A new full base and dated `pg_dump` archives are taken after 24 hours
or 24 incrementals. An unusable parent or failed incremental triggers one verified fresh-full
attempt, with the reason recorded in `chain.json` and the log. The dated logical archives are
fallback material, **not automatically substituted for the current captured state**.

Every input is checked with `pg_verifybackup`, including WAL, and the ordered chain is checked
with `pg_combinebackup --dry-run`. WAL is fetched without a background receiver; the server must
retain the WAL generated during capture, otherwise the backup fails explicitly.

To recover one database, use `export-database <name> --to <new.dump> [--snapshot S] [--yes]`.
Without `--yes` it only previews. Recovery verifies **every input before combining**, then
combines by ordinary copy into private scratch and verifies the result. It starts only that
private copy, with TCP, logical subscription workers and inherited server commands disabled,
exports the chosen database, stops it and removes the scratch. The original server and saved
inputs are not changed. Recovery holds the shared backup/retention lock. The output must be
a new file outside the entire backup destination, including when a path uses a symbolic link.
*Nuovo Mac → Database* uses the same path and still leaves existing destination databases alone.
Recovery needs the matching PostgreSQL tools and enough temporary disk space for the full cluster.

## Menu Bar App

Launch the app (no arguments) to get the menu-bar popover: a dark panel lit by the state
colour, sized to its content. Under the date of the last complete backup a badge says how long
ago it was: green under 24 hours, yellow from 24, red from 48.

```
┌──────────────────────────────────────────────┐
│ [▣] MacBackup4Dev        ( RoberdanBCK 1,4TB)│
│ ┌──────────────────────────────────────────┐ │
│ │  ╭──╮   Protetto · ultimo completo        │ │  ring: green shield when protected,
│ │  │✓ │   2 ore fa                          │ │  live % while a backup runs,
│ │  ╰──╯   oggi 07:42 · 0 errori             │ │  orange / red when it needs you
│ │  (171.604 file) (6 repo) (3 database)    │ │
│ └──────────────────────────────────────────┘ │
│ [!] Cartella non salvata  Ignora [Aggiungi]  │  ← coverage audit, one card per problem
│ Ultimi 14 giorni                       7/14  │
│ ● ● ● ● ● ● ● ● ● ● ● ● ● ●                  │
│ [   Esegui ora   ]   [   Ripristina…   ]     │
│ ┌─────────┐ ┌─────────┐ ┌─────────┐          │
│ │ Annulla │ │ Scegli  │ │ Pianif. │          │  tiles with coloured icons
│ │ripristin│ │cartelle │ │ ogni 1h │          │
│ ├─────────┤ ├─────────┤ ├─────────┤          │
│ │ Libera  │ │  Apri   │ │ Espelli │          │
│ │ spazio  │ │cartella │ │  disco  │          │
│ └─────────┘ └─────────┘ └─────────┘          │
│ Solo gli snapshot completi contano     Esci  │
└──────────────────────────────────────────────┘
```

- **Esegui ora** backs up what is configured, immediately.
- **Scegli cartelle** opens the folder picker. Every configured folder is listed (also the ones
  added by hand or from the coverage audit, under *Le tue cartelle*); **Tutti** never selects
  items that hold credentials (SSH keys, tokens): those are chosen one by one.
- **Ripristina…** opens *File* recovery first, with *Argomento* and *Nuovo Mac* also available.
  **Apri backup** and **Ripristina…** are disabled without the backup disk or while its
  encrypted store is opening. They check the mounted destination again when clicked.
- **Espelli disco** refuses while a backup runs (also a scheduled one), says which apps keep
  the disk busy, and forces the unmount only for recognized read-only indexers or antivirus.
  That includes Microsoft Defender when macOS itself names it (`dlp_agent` or
  `wdavdaemon_enterprise`) as the only holder: its data-loss prevention keeps any external
  volume busy a few seconds after files are written and never lets go (measured
  2026-10-11). The app then checks that no backup is running, flushes pending writes, retries
  normally, and only then forces. Any other visible program is never forced. An encrypted image
  attached but not mounted is detached too, so it cannot keep the disk busy.
  The menu stays open with a spinner during encrypted-store closure and disk ejection.
  *Disco espulso — Puoi scollegare il disco* appears only after the physical volume is
  unmounted; a failure stays visible with *Riprova*. The result survives closing and
  reopening the menu, and the success message clears when the disk is reconnected.
  Failed encrypted-store closure and physical-disk ejection show the actual macOS
  error from either command output stream, including an explicit unknown-owner
  indication when no process was identified. They do not guess that a backup or
  Finder is the cause or tell you to unplug. Ejection commands have a 120-second deadline.
- Problems appear with the button that fixes them: *Riprova* for an incomplete backup,
  *Aggiungi* / *Ignora* for a folder or database that is not backed up. The audit never
  suggests credentials, parked folders (`_name`), caches, a tool's own databases or git
  worktrees.
- Notifications say *Backup completo* or *Backup incompleto* with the reason, also for
  scheduled runs. Starting a backup while one is running shows the running one.

**Libera spazio…** opens a small menu (older than 1 month / 6 months / 1 year), shows a preview
and deletes only after explicit confirmation; the 3 newest complete snapshots are never
deleted. See [Freeing backup disk space](#freeing-backup-disk-space).

---

## Architecture

Single-binary `.app` bundle — no frameworks, no SPM, no Xcode project. Compiled with raw `swiftc`.

```
Sources/
├── App/
│   ├── AppDelegate.swift       # Menu bar, popover lifecycle, backup/restore/eject actions
│   ├── StatusManager.swift     # Polls status.json, manages AppState
│   ├── AutoUpdater.swift       # Scheduled check, verify, rename swap, relaunch
│   ├── UpdateSignature.swift   # Ed25519 verification of update archives
│   ├── IconManager.swift       # Animated menu-bar icon
│   └── main.swift              # Entry point: CLI dispatch or NSApplication.main()
├── Backup/
│   ├── BackupEngine.swift      # Core loop: QueueGate (never drops), workers, manifest, finalisation
│   ├── BackupEngine+Helpers.swift  # Mount validation, lock, per-file copy
│   ├── SnapshotManifest.swift  # Per-snapshot manifest + SnapshotCatalog (which snapshot is good)
│   ├── GitSafety.swift         # git bundle of unpublished commits per repository
│   ├── DatabaseDumps.swift     # SQLite online backup + pg_dump
│   ├── CoverageAuditor.swift   # Active folders/databases not backed up (no noise)
│   ├── AppInventory.swift      # Per-backup app discovery and explicit local-data coverage
│   ├── AppBundleCopy.swift     # Verified bundle copy, safe internal links, content deduplication
│   ├── AppCapture.swift        # Reserved app archive/catalog, completeness reporting
│   ├── AppInstallers.swift     # Homebrew installer hints, without copying package receipts
│   ├── AppRestore.swift        # Selected create-only app restore and move-aside undo
│   ├── SelectiveRestore.swift  # Topics, file versions, preview, atomic apply, per-file undo
│   ├── NewMacRestore.swift     # Checklist, repos, databases, Homebrew, LaunchAgents
│   ├── NewMacStages.swift      # "Nuovo Mac" a tappe: phases, progress, undo, shell/service checks
│   ├── ProtectionSummary.swift # "Protetto · ultimo completo …" for the menu
│   ├── RetentionManager.swift  # Pruning; protects the 3 newest complete snapshots
│   ├── SnapshotCleanup.swift   # Manual cleanup: preview, confirm, measure freed space
│   ├── FileScanner.swift       # Traversal; realpath-based relative paths
│   ├── HardLinker.swift        # Hard-link decision and copyfile (never COPYFILE_CLONE)
│   ├── RestoreEngine.swift     # Legacy whole-path restore + undo
│   ├── DestinationLock.swift   # Backup, restore and cleanup never overlap
│   └── Shell.swift             # Process runner with timeout and non-blocking drain
├── UI/
│   ├── PopoverView.swift       # SwiftUI popover (3.1 look)
│   ├── PopoverViewController.swift # NSHostingController: the popover follows the content size
│   ├── RestoreCenter.swift     # Ripristina window: Argomento / File / Nuovo Mac
│   ├── TreeView.swift          # Folder picker with tri-state checkboxes
│   └── AppUIState.swift        # Observable state shared between AppDelegate + SwiftUI
├── Config/
│   ├── ConfigManager.swift     # TOML config ([source], [databases], [coverage], [topics], …)
│   ├── ConfigDiscovery.swift   # Auto-discovery of dev tool paths
│   └── ScheduleManager.swift   # LaunchAgent bootstrap/bootout
├── Website/                    # "Siti web": crawler, archive, screenshots, panel kit, export, preview
├── CLI/
│   ├── CLIHandler.swift        # Subcommands
│   ├── CLIWebsite.swift        # website commands
│   ├── CLIRestore.swift        # 3.0 restore/coverage commands
│   ├── CLIRender.swift         # render-menu (debug)
│   └── CLIMeasure.swift        # measure-menu (debug)
└── Diagnostics/
    └── ErrorReporter.swift     # Error taxonomy, localised titles, suggested actions
```

**Key design decisions:**

- **No Full Disk Access** — whitelist model, kept honest by the coverage audit
- **A snapshot is good only if its manifest says so** — never "the newest folder"
- **Hard links for deduplication** — same as Time Machine, but transparent
- **`copyfile()` not `COPYFILE_CLONE`** — APFS cloning is dangerous cross-volume (see above)
- **Lock file with PID + timestamp + UUID** — stale lock detection survives crashes
- **`mountedVolumeURLs()` not `statfs()`** — `statfs()` returns success on ejected volumes
- **No SPM / no Xcode project** — single `swiftc` invocation, easy to audit

---

## Building & Testing

```bash
./build.sh                      # build (finds Xcode automatically)
./run-tests.sh                  # engine and recovery tests in isolated sandboxes
./run-tests.sh Applications.    # focused application capture/restore regressions
MACBACKUP_POSTGRES_TESTS=1 ./run-tests.sh --filter Postgres. # real, fresh PostgreSQL 17 clusters
./build-pkg.sh                  # distributable .pkg + .app.zip
VERSION=4.0.0 ./build-pkg.sh    # specific version
build/MacBackup4Dev.app/Contents/MacOS/MacBackup4Dev measure-menu   # real popover fits?
```

Tests cover the engine end to end in a sandbox (no file dropped, incomplete snapshots, git
bundles applied to a fresh clone, SQLite/WAL copies, coverage noise), retention protection,
selective restore and per-file undo, a whole *Nuovo Mac* rebuild, the folder picker, config
round-trips, login-item activation/approval/error handling through a fake macOS boundary,
application bundle/data recovery through the real engine, native restore model and CLI,
and the pre-3.0 suites. Application tests inject temporary app roots, homes and status
directories; they never restore into the user's `/Applications` or home. Releases: push a `v*` tag; the workflow runs the tests
and publishes the `.pkg` and `.app.zip`.

Native PostgreSQL integration tests are opt-in and report an explicit skip otherwise.
They require PostgreSQL 17 tools already installed, use only fresh Unix-socket clusters and
temporary backup/config/status paths, and exercise incremental capture, pruning, selective
export, missing-only recovery, corruption, full fallback and cancellation.

---

## Restore & Undo

Three ways, in the menu (**Ripristina…**) and in the CLI. Each one previews first and can be
undone file by file (`undo`, or *Annulla l'ultimo ripristino* in the menu).

Connect the backup disk and wait for the encrypted store to open, then choose
**Ripristina… → File → Sfoglia**. Open a folder, use the time controls to choose its saved
date, and preview either a selected file or the whole open folder. The folder stays open
while you move through time, including dates on which it did not yet exist. Layered native
transitions provide spatial context; Reduce Motion uses a simple fade instead.
Only complete snapshots appear in this browser.

For an accidentally deleted file whose folder you do not remember, choose **Cerca** and
search by filename or part of its path:
the search includes retained older backups, even if the newest one no longer contains it.
Results are limited to 200 distinct paths; narrow the search if needed.

Select the file and a saved version, then **Anteprima**. By default the restored copy goes
to `~/Desktop/Ripristinati <snapshot>` without replacing the current file. To recover at
the original location, turn off the Desktop option and make a new preview. Check the
destination and replacement counts, then confirm **Ripristina**. No files are written
before confirmation. Local **Annulla ripristino** does not require the backup disk.

```bash
MacBackup4Dev snapshots                    # completo / incompleto / non verificato
MacBackup4Dev topics                       # Warp, Terminale e shell, Claude Code, …
MacBackup4Dev restore-topic warp           # preview; add --yes to restore
MacBackup4Dev versions ~/.zshrc            # every distinct version of one file
MacBackup4Dev restore-file ~/.zshrc --snapshot 2026-10-04_190948 --yes
MacBackup4Dev export-database my_app_db --snapshot 2026-10-04_190948 --to ~/Desktop/my_app_db.dump --yes
MacBackup4Dev new-mac                      # checklist + preview of a whole new Mac
MacBackup4Dev new-mac --steps config,repos,databases --yes
MacBackup4Dev new-mac --stage app --apps system:Shoji.app  # preview saved app recovery
```

**Nuovo Mac** restores configuration files that are missing (never overwriting), clones each
repository on the branch and commit it had, puts unpublished commits back from the saved
bundle and the uncommitted files on top (so `git status` shows exactly what was local),
restores SQLite files and recreates absent Postgres databases. A half-restored folder in the
way is moved to `~/MacBackup4Dev-copie-parziali`, never deleted.

Only complete snapshots are offered by default. Restoring from an incomplete one requires
naming it with `--snapshot` and prints a warning.

## Auto-Update

The app updates itself, Sparkle-style, with no admin password and nothing to click.

- **When:** 30 s after launch, then at most every 6 hours (an hourly tick that asks GitHub only
  when due). Drafts and pre-releases are ignored.
- **Only genuine updates:** every `.app.zip` and `.pkg` on GitHub ships with a `.sig`, the
  Ed25519 signature made by the release workflow with a key that exists only as a GitHub
  Actions secret (`UPDATE_SIGNING_KEY`, with a backup in the maintainer's Keychain). The app
  embeds the public key (`UpdateSignature.swift`) and installs nothing unsigned or signed by
  another key. On top: `codesign --verify`, same bundle identifier, version equal to the
  release's and newer than the running one (no downgrades). `SHA256SUMS.txt` lists the hashes.
- **Never in the middle of work:** an update waits while a backup (also a scheduled one), a
  restore or a cleanup is running, and retries at the next tick.
- **Never half-installed:** the new app is copied beside the old one and swapped in with two
  renames in `/Applications`; if the second fails the old app is put back. A backup that
  started from the old binary keeps running. Then the app relaunches and notifies
  *MacBackup4Dev aggiornato*.
- **Installed by an administrator?** If the app is not the user's to replace (e.g. installed
  by a pkg before 3.2), the app does not install on its own: the banner offers the update, and
  clicking it opens the signed `.pkg` in Installer. The pkg hands the app to the logged-in user,
  so from then on updates are automatic.
- **Your choice:** the footer shows the version and the mode; click it for *Cerca aggiornamenti
  ora* and *Installa automaticamente* (on by default; off = banner only).

Releasing: push a `v*` tag. The workflow runs the tests, builds, signs both archives (it
fails if the secret does not match the public key in the app), writes `SHA256SUMS.txt` and
takes the release notes from the version's `CHANGELOG.md` section (it fails if there is none).


### The app is on the backup disk too

Every backup keeps a copy of the app at the top of the backup disk, unencrypted
(`<disk>/MacBackup4Dev.app`, always the installed version: refreshed at launch, when the disk
is attached and after each backup)
and one inside each snapshot (`_environment/MacBackup4Dev.app`, the version that made that
snapshot). On a new Mac without internet you can start it straight from the disk; older copies
and installers left there by previous versions are removed.

### New Mac, one phase at a time

*Ripristina… → Nuovo Mac* (or `MacBackup4Dev new-mac`) lists the phases in the safe order:
base tools (Apple's developer tools, Homebrew: one click starts each installer) → programs
(every package of the old Mac with its own checkbox; already installed ones are marked; one
failure never stops the others) → documents → repositories → databases → one per tool →
other configurations → applications from the backup → shell → services. Restore selected
app data before opening the recovered apps. Run one, check the Mac, go on; every phase only adds files and can be
undone alone. Nothing that starts at login is ever restored as a plain file: services
(LaunchAgents) are all off, each has its own switch, and one that fails right after
starting is stopped and moved to `~/MacBackup4Dev-copie-parziali/LaunchAgents/`. After the
shell and the services phases, restart the Mac before going on: if something is wrong, you
know which phase it was.

---

## Disclaimer

This software is provided **as-is**, without warranty of any kind. I built it for my own use and share it in the hope it's useful — but I take no responsibility for data loss, corruption, missed backups, or any other damage that may result from using it.

**Backup software is critical infrastructure.** Before relying on MacBackup4Dev for anything important:
- Verify your backups actually restore correctly (`mb4d restore`)
- Keep at least one other backup method (Time Machine, cloud, etc.)
- Test on non-critical data first

The MIT licence applies — use at your own risk.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Read [`CLAUDE.md`](CLAUDE.md) first.

## License

MIT — see [LICENSE](LICENSE)
