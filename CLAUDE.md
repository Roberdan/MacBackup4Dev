# CLAUDE.md — MacBackup4Dev (formerly RustyMacBackup)

## Project

Native macOS backup app (Swift, AppKit/SwiftUI). Single `.app` binary that acts as both menu bar app and CLI tool. No external dependencies. Target: macOS 14+ arm64.

**Product**: whitelist-only incremental backup with hard links. Time Machine alternative for MDM-restricted Macs. Dev-tool configs, arbitrary folders and recoverable application bundles.

**Name (4.0):** MacBackup4Dev. All names live in `AppIdentity`. Kept on purpose from 3.x: the
bundle identifier (update continuity, notification permission), everything on the backup disk
(`_rustymacbackup/`, `rustymacbackup.lock`, an existing `RustyMacBackup` folder), and
`~/.rustybackup-pre-restore` (undo data). Releases also publish `RustyMacBackup-<v>.app.zip`
(same app, old folder name) for 3.x updaters; the app renames itself on first launch.

## Build & Test

```bash
./build.sh              # compile + sign → build/MacBackup4Dev.app
./run-tests.sh          # tests → build/MacBackup4DevTests
./build-pkg.sh          # creates .pkg installer
```

App and test compilation use `-warnings-as-errors`, including on the hosted macOS 15 CI
toolchain, while targeting macOS 14. Background UI callbacks capture result values explicitly and use a new
weak capture at each nested asynchronous boundary.

**Release hygiene — one installed copy, always.** After any release, install or rollback test,
leave only `/Applications/MacBackup4Dev.app`: no hidden staging/rollback copies
(`/Applications/.MacBackup4Dev-*.app`), no unpacked `.app` in scratch or session folders, no
local installers older than the current version. Each leftover `.app` shows up as another
"MacBackup4Dev" in macOS app lists. `install.sh` sweeps `/Applications` and old installers;
an agent that unpacks or stages a copy elsewhere deletes it and runs `lsregister -u <path>` before
it reports done.

Version is set in one place: `VERSION` default in `build.sh`. `build-pkg.sh` reads it, the release workflow overrides it from the `v*` tag, and the CLI reads `CFBundleShortVersionString` at runtime.

## Module Map

```
Sources/
  App/          AppDelegate, AppIdentity, main, StatusManager, AutoUpdater, UpdateSignature, UpdateRetryGate, IconManager, LoginItemManager
  Backup/       BackupEngine(+Helpers), FileCompression, StoreCompression, PhaseTimings, EncryptedStore, HomeRewrite, HardLinker, FileScanner, RestoreEngine,
                RetentionManager, SnapshotCleanup, SnapshotRemoval, CleanupJob, SpaceBudget, DestinationLock, ExcludeFilter, EnvironmentSnapshot, StatusModels, BackupTypes,
                SnapshotManifest (+SnapshotCatalog), GitSafety, DatabaseDumps, CoverageAuditor,
                AppInventory, AppBundleCopy, AppCapture, AppInstallers, AppRestore, WorktreePolicy, SnapshotBrowsing,
                SelectiveRestore (+Topics, FileVersions), NewMacRestore, NewMacStages, ToolInventory, ProtectionSummary, Shell,
                NetworkShare (NAS), DestinationMove
  Config/       ConfigManager, ConfigDiscovery, AutomaticCoverage, DevEnvironment (first-launch scan), ScheduleManager,
                ScheduleRegistrationRefresher
  Website/      "Siti web" (docs/WEBSITE_BACKUP.md): SafeFetcher, WebsiteCrawler, SquarespaceAdapter, WebsiteArchive/
                Staging/Layout, WebsiteRenderer/Screenshots, WebsitePageRewriter, WebsitePanelKit/Secrets,
                WebsitePlacement/Fonts/Videos/ItemLinks/PageLayout (how a page looks),
                WebsiteCopy (reading), WebsiteExport/Gaps/WordPress, WebsitePreview, WebsiteProcess/Overview/Agent
  CLI/          CLIHandler, CLIRestore (3.0 commands), CLIWebsite, CLIPerf (perf, measure-compression), PruneOptions
  Diagnostics/  Log, ErrorReporter, DiskDiagnostics, FDACheck
  UI/           PopoverView, OnboardingView, EncryptionSetupView, LoginItemView, RestoreCenter, TreeView, AppUIState, ProgressBarView,
                SnapshotPickerView, SnapshotBrowserView, WebsitesView(+Model), DesignTokens, TreeWindowController, PopoverViewController,
                DestinationView
```

## ⚠️ CRITICAL KNOWN TRAP — COPYFILE_CLONE DESTROYS SOURCE FILES

**Do NOT use `COPYFILE_CLONE` flag with `copyfile()` across different filesystems.**

When copying APFS → ExFAT/HFS+ (or any cross-volume operation), `COPYFILE_CLONE` silently degrades to a **move** — it deletes the source file. This has destroyed the developer's Mac multiple times.

**Current safe implementation** (`HardLinker.swift:26`):
```swift
// COPYFILE_ALL = DATA|XATTR|STAT|ACL = 0x0F  (NO CLONE!)
let flags = copyfile_flags_t(UInt32(0x0F))
```

**Never change this to use `COPYFILE_CLONE` (1<<24) or any clone flag.** Even if Apple docs suggest it for performance, it is unsafe for cross-volume operations. The README erroneously still mentions "APFS clone support" — that line is wrong, the feature was removed for safety.

## Architecture Decisions

- **Single binary**: CLI mode detected via `ProcessInfo.processInfo.arguments`. If args present → CLI, otherwise → menu bar app.
- **Login startup (4.1.22)**: `LoginItemManager` reads `SMAppService.mainApp` status and
  changes login startup only on explicit user action, independently of backup schedules. `LoginItemView` registers
  the app first; only a real `.requiresApproval` status offers System Settings with a
  persistent guide. Display the observed macOS status, never optimistic success.
  `.notFound` is a failed service lookup, not a missing app or proof that startup is off:
  keep an explicit registration retry available and surface unchanged states/native errors.
- **Hard links for deduplication**: `HardLinker.shouldHardLink()` checks POSIX size + mtime delta < 0.001s. Only regular previous files are reused (never symlinks).
- **Application recovery:** `AppCapture` discovers `/Applications` and `~/Applications`
  on each backup, one grouping level only. Portable bundles live under the reserved
  `_rustymacbackup/applications/` namespace, not in ordinary file sources. Internal relative
  framework links are preserved; escaping, dangling or circular links require an installer.
  `AppBundleCopy` checks content, modes and signatures before reuse, never links live source
  files, and never uses clone flags. Failed copies prevent `complete: true`.
  `AppRestore` validates the catalog and copy, stages beside the target, and uses an exclusive
  rename: existing/running apps are untouched, nothing is launched or home-rewritten.
  Undo checks the recorded installation's device/inode and contents before moving it aside;
  cleanup makes only staging directories writable,
  never regular files that may be linked to older snapshots.
  An app whose source stamp (every entry's identity, change time, size, mode, flags) equals
  `sourceStamp` in the previous catalog and whose previous copy still matches is hard-linked
  from that copy by `reuseUnchanged`, with no content read and no signature check (scar
  2026-11-01: Outlook took 40+ minutes per backup). Keep the change time in the stamp: it is
  what catches a same-size edit with a restored mtime. Catalogs without a stamp get one full copy.
  Apps are captured at most once per `applicationCaptureInterval` (24 h): a snapshot in
  between holds only `_rustymacbackup/applications/same-as` naming the complete snapshot with
  the copies. `AppCapture.read`, `AppRestore` and new-Mac stages resolve it through
  `AppCapture.holder`; capture reuses from the holder, never from a reference; retention
  (`protectedNames`) keeps every referenced snapshot. Tests capture every run unless they ask.
  A launcher whose main executable is a link leaving the bundle (Claude Code's URL handler)
  is classified `installer` — "non autonoma, ricreata dalla sua app" — before any signature
  check or copy (macOS rejects such a bundle's signature); never weaken `isSigned` for it.
  The menu's "Dati delle applicazioni da scegliere" counts only `AppCapture.dataToChoose`:
  data the picker can still offer (never excluded apps' data, never excluded/unreadable data).
  The menu reads the persisted count through `AppUIState.appDataToChoose`, which trusts it
  only when it carries `AppCapture.dataCountRule` (a status written by 4.3.1 or earlier counted
  by the old rule and said "1 percorso non salvato" with everything selected); bump the rule
  whenever the counting changes.
- **Database copies (4.7):** SQLite `.backup` output is gzipped (`gzip -n`) to
  `_rustymacbackup/databases/sqlite/<rel>.gz`; the record carries `compression: "gzip"`. Records
  without it point at a plain copy (pre-4.7): `DatabaseDumps.restoreSQLite` handles both, writing
  beside the target and renaming, never overwriting. If gzip fails the plain copy is kept.
  A plain-mode PostgreSQL dump (`pg_dump -Fc` is not byte-stable) is hard-linked from the
  previous *complete* snapshot when `DatabaseRecord.fingerprint` matches: version + `pg_stat_database`
  (stats_reset, tuples ins/upd/del) + md5 of `pg_class` relfilenodes + sequence values + SHA-256 of
  `pg_dump -s` with the random `\restrict` lines removed. Taken BEFORE the dump so a racing write only
  causes an extra dump. + `pg_current_wal_lsn()` (cluster-wide, covers lagging counters;
  conservative: any cluster write forces a dump). `track_counts` off or a standby → no reuse. A reused
  record has `reused: true` and `SpaceBudget.added` does not count it as growth. Any failure → no reuse. Never use a clone flag for it.
- **Compression of new copies:** `FileCompression.copy` (decmpfs, LZFSE types 11/12; numbers in
  `docs/COMPRESSION.md`) compresses straight from the source, opened read-only, into a temporary file of
  the running snapshot, applications included. Never copy first and compress afterwards: on a NAS that
  wrote 2-5x more. The file is verified by reading it back (SHA-256 of what was read), gets the
  attributes `copyfile` would leave and the exact dates, is dropped if the source's size, mtime or ctime
  moved, then is renamed with `RENAME_EXCL`; the ACL goes on last (a "deny delete" entry blocks rename and
  unlink). Nil or an error leaves nothing behind and means the usual `copyfile`: never an incomplete
  snapshot. `SF_DATALESS` and already compressed sources are left to that path.
  Size and mtime must stay identical or the next backup copies everything again. Default on only with
  an encrypted store (`performance.compress` nil = that default; do not write it unless chosen).
  `bytesCopied` stays logical; `SpaceBudget.added` subtracts what compression saved.
- **Phase timings:** `PhaseClock` (monotonic, sleep excluded) fills `manifest.timings` and
  `status.json`. The manifest is written before the final rename and rewritten once after the maintenance to add
  the later phases; a failure there is only logged. The scan overlaps the copy: never add the two. The
  store closes after its last write: `status.store_close` holds that time until the next manifest records it.
- **Snapshot naming**: `in-progress-YYYY-MM-DD_HHmmss` during backup, renamed to `YYYY-MM-DD_HHmmss` on success.
- **4 parallel workers (4.1.4)**: backup entry points, scanner and copy tasks use background
  priority. Disk I/O uses the SDK constants, preserves an existing passive/throttled policy
  and restores the process policy on exit. Prepared directories are cached only within a run;
  copy failures invalidate the cache and a missing directory is recreated once.
- **Scan pacing (4.3.8):** the scanner's bird-safe pause is a minimum time per 50-file batch
  (`FileScanner.walk` waits only the shortfall). A fixed `usleep(5 ms)` measured ~60 ms at
  background priority and made the scan 10x slower (30k files: 38.6 s -> 3.4 s). A local index
  of the last snapshot was measured and rejected: `lstat` on the previous snapshot costs 0.08 ms
  per file on the real store (~17 s for 224k files); do not revisit without a new measurement.
- **Status file**: `~/.local/share/macbackup4dev/status.json` — updated every 500 files.
- **Progress (4.1.4):** `scan_finished` must be true before showing a backup percentage
  or copy estimate. Discovery totals are actual counts, never padding. Finalization
  has no copy countdown; restore progress has its own known total.
- **Schedule (4.1.4):** whole-minute intervals dividing a day use fixed calendar slots.
  Existing interval schedules migrate only when idle; arbitrary intervals and daily
  times are preserved. Migration holds `DestinationLock` through install and rollback;
  a busy destination is retried later. Never bootout a running backup to migrate its schedule.
  App startup also refreshes existing calendar/custom registrations after app replacement
  (a listed launchd job can still fail its cached code requirement). Hold the same lock,
  check for a scheduled process still opening the store, and retry busy/offline destinations.
  Never recreate a schedule removed by the user.
- **Config**: `~/.config/macbackup4dev/config.toml` (3.x paths are links to these, see `AppIdentity`)
- **Lock file**: `<destination>/rustymacbackup.lock` (PID-based, stale detection via `kill(pid, 0)`).
  Every reader asks `BackupLockFile.holderIsLive` (scar 2026-12-30, 4.7.2): the menu app runs
  backups in-process, so a marker it could not delete (NAS gone mid-run) named the live app and
  blocked every backup for a day. Own PID = live only while its session is registered here.
  "Interrompi" sends SIGTERM to that PID when the backup runs in its own process (scheduled);
  the CLI turns SIGTERM into `BackupEngine.stop()` (`CLIHandler.stopOnSIGTERM`).
- **Recovery copy:** the installed app copies itself, unencrypted, to the top of the physical
  backup disk (`Config.diskURL`) when the version differs. This maintenance runs outside
  `BackupEngine.run`, after launch, mount or completed backups when idle; it must never
  extend a scheduled job's lifetime or hold its destination locks. The physical-root
  operation lock serializes refreshes without waiting; unique staging and rollback keep
  the previous copy. Copy commands time out after 60 s, not metadata/rename operations.
  CLI-only backups keep the snapshot's app copy but do not maintain the physical-root app.

## 3.0 invariants (scar 2026-10-06 — do not weaken)

- **A snapshot is good only if its manifest says `complete: true`.** `SnapshotCatalog` is the
  single source for "which snapshot is good": restore defaults, retention protection and the
  menu all ask it. Never pick "the newest directory" anywhere else.
- **Excluded source roots are not missing protected sources.** Filter them before
  existence checks and manifest recording. Restore undo data (`~/.rustybackup-pre-restore`)
  is always excluded, even with old configs. Deleted sources are recorded without making
  an otherwise successful backup incomplete; keep them configured so recreated paths are
  backed up again. Unreadable sources, disconnected source disks, no remaining sources and
  the large-drop guard still make snapshots incomplete. Glob optimization must preserve
  Unicode and slash boundaries.
  An intentional cleanup may be confirmed for one manual run with `backup --accept-cleanup
  LAST_COMPLETE --expected-files COUNT --yes`: the baseline must still match, a further drop
  below 70% of the expected count is refused, all other checks remain required and the
  manifest records the confirmation. Retention keeps the confirming snapshot and its
  pre-cleanup baseline for 30 days; old manifests are never relabelled.
- **The scanner → copy queue must never drop entries.** `AsyncStream` stays `.unbounded`,
  bounded by the `QUEUE_LIMIT` semaphore. `bufferingNewest`/`bufferingOldest` drop silently.
- **Never fall back to the bare file name for a relative path** (`FileScanner`): use
  `realPath` (realpath(3)); `resolvingSymlinksInPath` strips `/private` and breaks prefixes.
- **Interrupted runs and pruned snapshots go through `SnapshotRemoval`** (scar 2026-11-01:
  13 `in-progress-*` left because `try? removeItem` stopped at one protected entry). After a
  refused removal it unlocks directories (ACL, user flags, owner rwx) and only single-link
  files; a file with more links belongs to a good snapshot too and is never unlocked.
  Leftovers are logged and thrown, never ignored.
- **Cleanup job (4.5):** "Libera spazio" and `prune --yes` save a plan (`cleanup-job.json`)
  and run `CleanupJob`: under `DestinationLock` it re-checks eligibility (never the newest,
  never `protectedNames`), renames one snapshot `.deleting-*`, releases the lock and removes it
  with `SnapshotRemoval.remove(_:isCancelled:)` (4 parallel fts walks; refusals fall back to the
  careful unlock pass). It stops between files when paused, when a backup runs, before an eject
  or when the disk goes; it finishes `.deleting-*` leftovers first when resumed. While a plan
  exists `cleanStaleInProgress` leaves `.deleting-*` to it.
- **Space limit (4.6):** `[retention] max_gb` (GB of 1024³, as the app displays) and `min_days`.
  After a backup the app plans a `CleanupJob` with `SpaceBudget.candidates` (oldest first, older
  than `min_days`, never `protectedNames`) and `stopBelowBytes` = 90% of the limit; the job checks
  the used space before each snapshot. Used space = the store volume's `ATTR_VOL_SPACEUSED`
  (in an encrypted image "size minus free" counts the backing disk), capacity = `diskURL`.
  A user's cleanup replaces a limit job. Growth = `bytesCopied` + saved database bytes.
  Encrypted stores only (a plain disk's used space includes other files); three deletions in a
  row that free nothing stop the limit job.
- **Retention never deletes the 3 newest complete snapshots** and does nothing when the newest
  snapshot has a `shrinkWarning` (new or emptied Mac).
- **Restore writes beside the target and renames into place; undo.json lists replaced AND
  created files.** Tests must pass a temp `undoRoot`/`home`: never write into the real home.
- Tests run the real engine with `BackupRunOptions(home:)` and `StatusWriter(directory:)`
  pointed at a sandbox: never the user's status file. `EncryptedStore.stateDirectory`
  also points at test-only temporary state: never the app's live compaction lock or markers.
- **The picker must never drop a configured source** (scar 2026-10-07): every
  `enabledPaths` entry discovery does not know is listed under "Le tue cartelle". "Tutti"
  never selects `sensitive` items. "Esegui ora" never opens the picker.
- **The popover's controller is the NSHostingController itself** (`sizingOptions =
  .preferredContentSize`). Never wrap it in another view controller: NSPopover then stays at
  320×320 and clips. Check layout changes with `MacBackup4Dev measure-menu` (real popover),
  not only `render-menu` (content only).
- **Nothing that starts at login is restored by a file restore** (scar 2026-10-06):
  `NewMacRestore.isLoginSensitive` (LaunchAgents/Daemons, login items, `com.apple.*` and
  ByHost prefs) is filtered out of every phase, every topic and the legacy `.config` step.
  Services come back only one at a time, off by default, watched after starting
  (`installAndWatch`), moved aside if they fail. The shell phase undoes itself if a login
  shell no longer starts (`shellProblem`).
- **First launch never walks cloud folders** (links into ~/Library/CloudStorage, OneDrive,
  Dropbox, iCloud) and never proposes credentials (`DevEnvironment.looksSecret`, token-bearing
  `~/.config` tools). The scan does not measure sizes (0.4 s); `config(from:)` measures only
  what was chosen. First launch inventories installed programs (`ToolInventory`);
  the separate `AppCapture` pipeline copies portable apps during backup, not first launch.
  Additional application preferences/support paths are sensitive picker candidates, off
  by default; never duplicate paths already represented by known tools with a different
  sensitivity. No automatic container, Keychain, secret or login-service recovery.
- **Never save the config loaded at launch:** re-read it (`freshConfig()`); never generate a
  default config over an existing file. The relaunch after an update goes through
  LaunchServices (a child process dies with the app). One copy at a time via a distributed
  notification registered `.deliverImmediately` (never NSRunningApplication.terminate:
  silently blocked; plain observers: suspended for a menu-bar app).
- **Backup/retry preferences (4.1.18):** `Config.forBackup` reads current saved choices.
  A normal start never passes cached paths or replaces the source list. In 4.3,
  `AutomaticCoverage.prepare` reloads the file and only appends safe newly discovered
  items before manual and scheduled backups; explicit picker confirmation replaces the
  list and remembers unchecked items in `coverage.ignore`. Exclusions and partial
  selections win. Credentials, private agent data, cloud and worktrees are not auto-added;
  PostgreSQL and sensitive app data remain explicit. `coverage.auto_include = false`
  disables additions. A concurrent config edit aborts preparation instead of being lost.
  Failed copies remain errors (since 4.4.1 a file deleted between scan and copy, with no
  `.<name>.icloud` placeholder, is recorded as a skip: nothing is left to save) but do not count toward
  the post-save source-disappearance emergency guard.
  In 4.3.2 a folder holding chosen paths is never "rejected" (picker choices of children
  must not block new projects under it; a confirmed choice also clears a stale rejection
  of such a folder). `AutomaticCoverage.plan` is the single rule: `prepareReporting` applies
  it and `pending` previews it read-only for the menu, so the two always agree. Every backup,
  from the menu or the schedule, goes through `prepareAndRun`, which records the additions in
  `status.json` (`auto_included`) and the manifest; the menu shows "Aggiunte da sole: N".
  Additions made for a run that cannot start (disk absent) are kept in their own file
  (`auto-included-pending.json`, next to the status file: a running backup keeps rewriting
  the status) until a snapshot records them; the engine writes it before any check that
  can end the run.
  Discovery walks every source for databases (measured 1–2 minutes on a 171-source
  configuration, 5 minutes on a loaded Mac): neither the menu preview nor the preparation
  before a backup may do it, not even without an earlier check. Both pass `knownDatabaseGaps`
  (`coverage.json`, written by the last backup's own check), and
  `AutomaticCoverage.knownDatabases` keeps only entries inside a saved folder that
  `stillThere` revalidates (still a plain, non-empty, recent, non-linked file, its path
  absolute with no `.`/`..`/empty part: the file is read back, so it is never trusted
  blindly). Folders and what a newly added folder holds are still discovered right now.
  **Databases in saved folders (4.3.4, Roberto 2026-11-01):** database files are excluded from
  the plain copy, so a database not in `[databases] sqlite` is in no snapshot. The coverage
  check runs inside the backup right before `DatabaseDumps.captureAll` (one walk per backup);
  `AutomaticCoverage.databasesToSave` (`knownDatabases` + `Admission` + `plan`, nothing with
  `auto_include = false`) picks what it found that a preparation would add, and the same
  backup saves it. Never write the settings mid-run: those databases are recorded in the
  status (`auto_included`), the manifest (`automaticallyIncluded`) and `coverage.json`
  (`addedByBackup`, no longer in `gaps`); the next `prepareAndRun` writes them in from there
  and passes them as `alreadyRecorded`, so they are announced once. `AutomaticCoverage.Admission`
  is the one admission rule for the preparation and the backup: change it there only.
- **Preparation is bounded (scar 2026-11-28):** a scheduled backup logged nothing for 6 h 12 min
  before the engine started. `discover` (DevEnvironment.scan, `holdsCredentials`' directory
  listing, link checks) ran unbounded on the calling thread, and only the audit parts had cloud
  downloads off; a cloud-only folder blocks in the kernel. `AutomaticCoverage.boundedDiscover`
  runs it on its own thread with `withoutDownloads` and waits `discoveryTimeLimit` (120 s); past
  it the backup runs with the saved settings and adds nothing (a picker confirmation fails
  instead, never saved without discovery). `prepareAndRun` logs each pre-engine step.
- **Coverage check (4.3.4):** the check runs on a thread of its own and gets at most
  `CoverageAuditor.timeLimit` (10 minutes; about a minute on the real 171-source
  configuration). Past it the backup goes on with what was found and `coverage.json` says
  `complete: false` with the reason, keeping the gaps found plus the previous report's gaps it
  could not check again. The report is written as soon as the check ends; a stop during it
  abandons the unfinished snapshot (F-02: its databases are not saved yet). Every audit walk
  switches cloud downloads off for its own thread (`IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES`,
  thread scope, OFF; the process default is ON) and never lists or opens an entry flagged
  `SF_DATALESS`; such entries and folders that cannot be opened are counted in `unchecked`.
  `Shell.run` closes its pipes itself: never leave a `Pipe`'s handles to the autorelease pool
  (2026-11-01: 972 open pipes in one finalization).
- **Temporary worktrees (4.3):** file scanning never copies linked git worktrees or
  `worktrees` / `.worktrees` containers, including with old configs. Cleanup only unlinks
  historical linked-checkout copies whose exact live path is ENOENT, whose main `.git`
  directory is present, and whose snapshot belongs to this Mac. Hold `DestinationLock`,
  preserve live/uncertain copies, record each removal in the manifest and never chmod
  regular files shared with other snapshots. Repository history is untouched.
  Since 4.3.2 copies are found by marker (a `.git` file `gitdir: <home>/…/.git/worktrees/<name>`)
  anywhere in a snapshot except `_rustymacbackup`, `_environment`, `Volumes` and `.git`
  stores; the main repository must be a real directory under the home folder and neither
  `<home>/<path>` nor `/<path>` may exist. ENOENT counts as absence only when the nearest
  existing folder above the path is a real, reachable directory (a link to an unplugged disk
  also says "not found"). Snapshots made before 4.3.0 are searched once
  (`WorktreePolicy.search` stops between two folders when the 30 s budget, `cancelled` or a
  test's `maxFolders` say so and `manifest.worktreeSearch` resumes it) and the result is
  remembered in `manifest.temporaryWorktreeCopies`; searched snapshots are only re-checked,
  never walked again (`cleanup-worktrees` forces a new search). The search runs at the end
  of the backup, after the copy and with the disk priority still lowered: never before the
  copy, which must not wait for it. Never search every snapshot at every backup, never trust a
  remembered or half-done list without `isSafeRelative` and the realpath containment check.
  A copy is removed only when `WorktreeContents.inspect` (git, with the main repository's
  rules, `ls-files --others --ignored`) finds nothing ignored except known caches: files git
  ignores are in no commit and a deleted worktree's copy may be the last one (tinyMatrix
  helpers, 2026-10-31). A copy with other ignored files, or one git cannot examine, is kept
  and listed; the first kind is remembered in `manifest.retainedWorktreeCopies` and not
  inspected again unless `cleanup-worktrees` runs. Untracked work that is not ignored is not
  protected by this rule.
- **Temporal restore (4.3):** the File tab defaults to folder/date browsing. Only complete
  snapshots are browsable; preserve the current folder when changing date. Preview then
  explicitly confirm writes, defaulting to a Desktop copy. Native temporal transitions
  honor Reduce Motion. Search and topic recovery remain available.
- **Encrypted store (4.1):** destination lives inside `/Volumes/<encryption.volume>`, an
  encrypted sparsebundle on the disk (`Config.diskURL` = the physical disk: name it, measure
  it, eject it — closing the store first). Password chosen by the user, in the login Keychain,
  ALWAYS read/written via `/usr/bin/security` (stdin for writes): never SecItem from the app
  (ad-hoc signature changes at each update → prompts → scheduled backup blocked). Secrets go
  to child processes on stdin, never in arguments. `KeychainStatus.h` keeps the unavoidable
  legacy lock-status query behind a read-only compatibility boundary; it never reads secrets
  or unlocks the Keychain. `isVolumeReallyMounted` includes hidden
  volumes (the store is nobrowse).
- **Updates install only if signed by the release key** (`UpdateSignature.publicKeyBase64`;
  private key = GitHub secret `UPDATE_SIGNING_KEY`, backup in the maintainer's Keychain as
  "RustyMacBackup update signing key (Ed25519)"). Rotating the key means shipping the new
  public key in a release signed with the OLD key first. Never install during a backup,
  never downgrade, never rsync over the running bundle. An update put off by a backup is
  retried by `UpdateRetryGate` at the first status poll after the disk falls quiet (4.3.7:
  the hourly tick kept meeting the next hourly backup), once per quiet spell; an install put off
  as busy also arms it (`deferred`: a backup shorter than a poll is never seen); the app's own
  update never counts as busy there, or a failed download would retry every 30 s.
  Busy is `DiskActivity`: the polled state reads idle during in-app restores, so tree
  restores/undos count in `restoresInFlight` and the "Ripristina" window through its models'
  `writesInFlight` (`isWriting`), never `busy` (cleared by any folder load, even mid-restore).
  `AutoUpdater.install` asks `readyToSwap` (disk still quiet, no scheduled job) after the
  download and throws `.postponed` otherwise; once it says yes, `AppReplacement.inProgress`
  refuses new backups, restores, cleanups and window writes (restore, stages, undo, store
  creation) for the seconds before the relaunch quits the app.
- **Git in iCloud folders (4.3.15):** git failing with EDEADLK (mmap of a cloud-only object)
  makes `GitSafety` download only the repository's `SF_DATALESS` object entries (thread-scope
  materialization ON) and retry once; a remaining failure stays an error. Never turn it into a
  warning: such repositories may have no remote (4.3.14 did, and missed loose objects).
- **Cloud-only files (4.7):** `processFile` checks `SF_DATALESS` first (lstat, no download). An
  unchanged cloud-only file (size + mtime match the previous copy) is linked from the newest
  snapshot, or from the last complete one when the newest lacks it, and the rights-protection check reads that copy: never download what is already saved
  (scar 2026-12-09: 37,099 Documents files errored because the check read the evicted source).
  A new/changed one is downloaded on the copy thread (`CoverageAuditor.withDownloads`) and saved;
  a failure stays an error, never an old copy. `GitSafety` also retries on "not a git repository"
  after downloading cloud-only `.git` metadata; SQLite files and side files are downloaded first.
- **Missed scheduled backups (4.7):** the menu app's status poll (`catchUpNASBackup`) starts a
  backup when the schedule is on, on wall power, nothing runs, the disk (`diskURL` mounted) or
  NAS is there and `backupIsOverdue` (last complete older than the interval + 2 h); at most one
  attempt per 30 minutes. Scar 2026-12-10: a 2-minute night wake ran the job before the disk was
  back and the next try was a day later.
- **NAS destination (4.4):** a NAS shared folder plays the backup disk: the encrypted
  sparsebundle lives on it (`encryption.share = "smb://user@host/share"`; `Config.diskURL` is
  the mount point). `NAS.ensureMounted` checks the SMB port first (NetFS alone waits 60 s for an
  absent NAS), mounts with NetFS `NoUI` + `SoftMount` and no password (macOS's network
  authentication reads its Keychain item; never put a password in arguments) and refuses a
  mount point other than the saved one. `prepareAndRun` mounts before every backup and, when
  the app mounted it (`NAS.markMountedByApp`), closes the store and unmounts afterwards; a
  share the user mounted in the Finder is left alone. A scheduled run that finds the NAS
  unreachable is skipped quietly, not an error. While unmounted the menu is not "disco non
  collegato": `ProtectionSummary` is rebuilt from `protection.json` briefs (re-aged with the
  current time). Restore/open-folder connect on demand (`withBackupConnected`), idle app mounts
  are released after 10 minutes. Network boundary: `NAS.boundary` (tests fake it; never touch
  the user's shares).
  **Which mounted folder is the share (scar 2026-12-29, 4.7.1):** the config keeps the Bonjour
  name, the mount table often shows the IP (`//domain;user@192.168.1.20/MacBackup`), so
  `sameShare` alone missed it, NetFS said EEXIST and every backup failed. `NAS.entry(of:expected:in:)`
  is the one rule: same folder name at the expected mount point (parent of `setup.container`)
  whatever the host; elsewhere the host too. Pass `expected` everywhere (`expectedFolder`). The
  `nas-mounted-by-app` marker holds the mount-table form; a remount by another address is the
  user's and is never unmounted. A failed `NoUI` mount opens macOS's login window (`AllowUI`)
  only in the menu app (`NAS.mayAskForLogin`); the scheduled CLI throws `loginNeeded`.
- **Moving the backups (4.4):** `DestinationMove` copies the image with `rsync -a` into
  `<image>.copia-in-corso` (resumable), opens the copy and requires the same newest complete
  snapshot before renaming and switching; the old disk is never modified. It holds
  `destination-move.lock` (flock) for the whole move and `BackupEngine.run` refuses to start
  while it is held. Release `DestinationLock` before closing the store: its open file lives
  inside the image and makes the close fail (found by the test, 2026-11-29).
- **The coverage audit never suggests credentials, `_parked` folders, caches/profiles or
  databases inside a tool's hidden folder** (`CoverageAuditor.isNoise`).
- **Website copies (`Sources/Website`, design and notes in docs/WEBSITE_BACKUP.md):** a crawl runs in a
  process of its own (`website backup`), never inside `BackupEngine.run` or `prepareAndRun`; it never takes
  or waits for `DestinationLock` and can never make a snapshot incomplete. `current/` becomes an ordinary
  source after the first complete copy. Archive paths are hashes, never names from the site: a page at
  `/downloads` would match `ExcludeFilter` and vanish from the backup (a test runs every path through it).
  The crawl writes in `staging/` and takes the place of `current/` with one `RENAME_SWAP`, postponed while a
  Mac backup runs. Every request goes through `SafeFetcher`: GET/HEAD only, no cookies, public addresses
  only, never `/config` or `/api`, one at a time, robots.txt and 429 respected; never raise the pace.
  Other hosts (`SafeFetcher.guest`) are asked only for font files named in the site's own CSS and for plain video covers, one file at a time.
  Archived pages run scripts only in `WebsiteRenderer`, with the network blocked, WebRTC included (it gets
  past content rules: keep `guardScript`). Everywhere else (`page.html` of an export, `WebsitePreview`) no
  script at all: `WebsitePageRewriter` in `.reading` removes them and the policy forbids them. The preview
  listens on 127.0.0.1 only, checks `Host`, never turns a request path into a file name, and ends with the
  app that started it. Panel secrets are redacted at import, before anything is written; form responses are
  refused. An export contacts nobody, checks every file against the manifest, never uses a clone, appears
  with one rename, never over an existing folder, and writes what is unknown in `GAPS.md`: never a guess.
  Tests use `MockSiteServer` and invented `example.com` sites only: no real site name anywhere in the repo.

## Known Critical Issues (from 2026-03-20 audit)

Status 2026-10-07: all P0 fixed. P0.4 closed in 3.2.0: updates are Ed25519-signed by the
release workflow and verified against the public key in `UpdateSignature.swift`, then
swapped in with renames (no rsync).

### P0 — Must fix before wide distribution

| ID | Location | Issue |
|----|----------|-------|
| P0.1 | `BackupEngine.swift:44-45` | `cleanStaleInProgress()` runs **before** lock acquisition — concurrent run can delete active in-progress dir |
| P0.2 | `BackupEngine.swift:191` | Cancelled backup still renames `in-progress-*` to final snapshot — partial backup looks valid |
| P0.3 | `BackupEngine+Helpers.swift:8-11` | Mount validation uses only `statfs()` — stale `/Volumes` mountpoint can redirect backup to internal disk |
| P0.4 | `AutoUpdater.swift:51-89` | Updater does `rsync --delete` with no signature verification and no rollback |
| P0.5 | `RestoreEngine.swift:118-123,173-210` | Undo restore replaces entire top-level dirs, not individual files — can destroy newer files |
| P0.6 | `BackupEngine+Helpers.swift:67-80` | Error categories use Swift type names as keys; `ErrorReporter` expects semantic keys (`permission_denied` etc.) |

### P1 — High priority

- `HardLinker.swift:13`: mtime tolerance 1.0s can miss same-size edits — reduce significantly
- `FileScanner.swift:61-66`: traversal errors swallowed (errorHandler always returns `true`)
- Multiple `try? statusWriter.write(...)` silently drop persistence failures
- `RestoreEngine.swift`: restore has no free-space preflight
- `ScheduleManager.swift:57-74`: uses legacy `launchctl load/unload` — migrate to `bootstrap/bootout gui/<uid>`

## Forbidden Paths (hardcoded)

Never allow backup of: `Library/Mail`, `Library/Messages`, `Library/Safari`, `Library/Containers`, `Library/Mobile Documents`, `Library/Caches`, `/Library`, `/System`, `/etc`, `/Applications`, `/usr`, `/opt`, `/private`

These remain forbidden **ordinary file sources**, including in the picker. The separate
application pipeline reads individual portable bundles; do not broaden the file whitelist
to implement application capture or allow generic restores into `/Applications`.

`Library/CloudStorage` (OneDrive/Dropbox/Google Drive) is forbidden the same way but lives in
its own list (`ConfigDiscovery.cloudStoragePrefixes`), gated by `isForbidden(_:allowCloudStorage:)`
and `ProtectionConfig.includeCloudStorage` (config.toml only, no UI checkbox — see README
"CloudStorage opt-in"). Kept separate from the list above because the risk is different: a
sync-provider/DLP concern, not the daemon-crash one that applies to the others.

**The picker (`TreeSelectionModel.addCustomPath`, used by "Aggiungi percorso") must call
`isForbidden` before adding anything.** Before 2026-09-27 it didn't: `NSOpenPanel` lets the
user browse anywhere, so a forbidden path (e.g. CloudStorage) would show up checked in the
tree even though `BackupEngine` would still block it at run time — confusing, and the origin
of a real bug report ("why is OneDrive even in the list").

## UI State

- **Never stat the store on the main thread (scar 2026-12-10):** after an unclean close macOS runs
  `fsck_apfs` on it and every stat waits; the menu froze. `refreshBackupAccess` asks
  `StoreProbe` (background stat, waits at most 0.5 s, `.busy` while one is pending, keeps the
  previous state); `isVolumeReallyMounted` builds its URL with `isDirectory: true` (no stat).

- `AppUIState.hasBackups` calls `RestoreEngine.findBackupSnapshots()` as a computed property — **disk I/O in view layer**. Do not make it worse; cache this.
- Stop button sets UI to idle before engine fully drains — expected, tracked as P2.

## Testing

Tests live in `tests/`. Run via `./run-tests.sh`. No SPM/Xcode project — raw `swiftc` compilation.
Covers: ExcludeFilter, Retention, Config parsing, BackupEngine, HardLinker, legacy config migration,
and (3.0) SafetyTests (real engine runs in a sandbox), RestoreTests, ProtectionSummaryTests.
LoginItemTests use a fake macOS service boundary to cover registration, approval-only
settings routing, failed-lookup recovery, cancellation, failures and status refresh without
changing real login items.
Application tests use `AppTestFixture` with temporary application roots, homes, status and
undo directories, including real engine, CLI and native restore-model operations.
Other engine fixtures disable app capture explicitly; never let a test scan real installed
apps or restore into the real home. `./run-tests.sh Applications.` runs just these regressions.
Native PostgreSQL integration tests are opt-in:
`MACBACKUP_POSTGRES_TESTS=1 ./run-tests.sh --filter Postgres.`. They use fresh PostgreSQL 17
Unix-socket clusters and explicit database environments, never the user's running server.
Their engine runs also disable application capture.
