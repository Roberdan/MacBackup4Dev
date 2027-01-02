# Changelog

## [Unreleased]

## [4.8.0] - 2027-01-02

### Added
- **Copies of public websites ("Siti web").** A new window in the menu keeps a read-only copy of one or
  more public sites (any site; Squarespace gives richer data): pages, files, offline pictures of each page,
  weekly on wall power, saved by the Mac backup. It can import panel settings collected by hand and export
  a folder to rebuild a page, a section or the whole site. It only reads: `GET`/`HEAD`, no login, no forms.
- **Backups take less space and write less to the disk or NAS.** New copies in the encrypted store are
  compressed by the file system while they are read, and still open as normal files. `[performance] compress = false` turns it off. `measure-compression
  <folder>` shows the gain on your files.
- **How long each part of a backup takes.** Every backup records the time of each phase; `perf [--last N]`
  shows the last ones side by side.

## [4.7.2] - 2026-12-30

### Fixed
- **Backups stopped for a day at "C'è già un backup in corso" with nothing running.** A backup
  started from the menu failed while the NAS was away and could not delete its "backup running"
  marker; when the backup disk came back, the marker named the menu app itself, still running,
  so every later backup thought one was in progress. A marker written by this app counts only
  while that very backup is still going.

## [4.7.1] - 2026-12-29

### Fixed
- **Backups on a NAS failed with "File exists" and a message about the password.** The settings
  keep the NAS's network name (`UNAS-Pro._smb._tcp.local`) while macOS lists the connected
  folder by its address (`192.168.1.20`): the app did not recognise its own folder, tried to
  connect it again and failed. The same folder name connected where the backups live is now the
  NAS folder whatever the address; elsewhere the address must match too. The app no longer
  disconnects a folder that was connected again another way (by the Finder or the NAS's app).

### Changed
- **Connecting the NAS asks for user name and password when needed.** When the connection without
  a window fails, a backup started from the menu opens macOS's own login window (user name filled
  in, "Remember in Keychain"); a scheduled backup cannot show it and says to start one from the
  menu. Errors no longer blame the password when it is not the cause.

## [4.7.0] - 2026-12-08

### Added
- **After a big intentional cleanup the backups become complete again.** A drop below 30% of the
  files of the last complete backup keeps every backup "incomplete" (it looks like an emptied Mac).
  `backup --accept-cleanup LAST_COMPLETE --expected-files COUNT --yes` accepts it once, for that
  manual run only: the named backup must still be the last complete one, another drop below 70% of
  the expected count is refused, every other check (copy, folders, git, databases, apps) still
  applies, the manifest records it, and the pre-cleanup backup is kept for 30 days. No existing
  backup is relabelled. `backup` now rejects unknown arguments.
- The menu has a **Disco o NAS** tile to change the backup disk or NAS; it is disabled while a
  backup, restore, cleanup, eject or move is running.

### Changed
- **Smaller database copies.** SQLite copies are saved gzip-compressed (`<name>.gz`, manifest
  `compression: "gzip"`), typically 3-6x smaller. Older plain copies stay valid; restore reads both
  (`DatabaseDumps.restoreSQLite`, equivalent to `gunzip -c`).
- **Unchanged PostgreSQL databases are not dumped again.** A plain `pg_dump` of a database whose
  fingerprint (server version, `pg_stat_database` counters and reset time, relation `relfilenode`s,
  sequence values, hash of the schema-only dump) matches the previous complete snapshot's is
  hard-linked from it. The fingerprint is taken before the dump and stored in the manifest
  (`fingerprint`); any doubt means a fresh dump.

### Fixed
- **The menu app no longer freezes while macOS checks the backup disk** ("not responding" after
  the Mac slept with the backup open). The check of the backup folder runs in the background and
  the menu keeps what it knew until the disk answers again.
- **A missed nightly backup is done as soon as possible.** If the Mac was asleep (or woke only for
  a moment and the disk was not there), the menu app starts the backup once the disk is connected,
  the Mac is on wall power and the last complete backup is older than the schedule plus 2 hours
  (until now only a NAS was caught up this way; the next try was a day later).
- **Files macOS kept only in iCloud no longer make the backup incomplete** (2026-12-09: 37,099
  Documents files, plus git repositories and SQLite databases there). An unchanged one is linked
  from its previous backup copy, which is the copy the rights-protection check reads, so nothing
  is downloaded. A new or changed one is downloaded, then saved; if that fails it stays an error.
  Git repositories whose HEAD/config/refs are cloud-only, and cloud-only SQLite databases, are
  downloaded before being saved.
- Reusing an unchanged PostgreSQL dump is now safe with `track_counts = off` (no reuse) and with
  lagging statistics (the WAL position is part of the fingerprint; a standby never reuses). A reused
  dump (`reused: true` in the manifest) no longer counts as growth for the space limit.
- A scheduled backup could sit silent for hours before copying: the search for new folders ran
  without a time limit and without switching off cloud downloads. It now has its own thread and a
  120 s limit (the backup then runs with the saved settings), and each step before the copy is logged.

## [4.6.1] - 2026-12-01

### Added
- Under the date of the last complete backup the menu says how long ago it was ("2 ore fa",
  "30 ore fa", "3 giorni fa"), green under 24 hours, yellow from 24, red from 48: how fresh the
  backup is at a glance.

## [4.6.0] - 2026-11-30

### Added
- **Space limit for the backups.** *Libera spazio → Limite di spazio…*: choose the most space
  the backups may use; after each backup the oldest snapshots are removed in the background until
  they are back 10% under it (encrypted backups, so also on a NAS). The last 7 days (configurable) and the 3 newest complete snapshots
  are never removed; when the limit cannot be met you are told. The window estimates how many
  days of history fit (one full copy plus the measured growth per day, database copies included).
- `space [--limit GB]` prints used space, one full copy, growth per day and days that fit.

## [4.5.0] - 2026-11-30

### Added
- **"Libera spazio" runs in the background and can be paused.** The menu shows how many old
  snapshots are removed, the estimated time left and the space freed; **Pausa**, **Riprendi** and
  **Annulla il resto**. It steps aside during a backup, stops before ejecting the disk, and
  resumes by itself after the backup, when the disk is back or after a restart (its plan is
  saved on the Mac). New periods: 1 and 2 weeks. `prune --yes` uses the same job (Ctrl-C stops
  it, the app resumes it); `prune ... --yes --in-app` hands it to the app.

### Changed
- Old snapshots are deleted four files at a time: 2.4x faster on an encrypted image (100,000
  hard-linked files: 15.3 s → 6.4 s). Also used by retention and the leftover cleanup.

## [4.4.1] - 2026-11-29

### Fixed
- A file deleted while the backup runs (for example a git branch removed by another program
  between the scan and its copy) no longer makes the backup incomplete: there is nothing left to
  save, and it is recorded with its reason. A file iCloud moved off the Mac (its `.icloud`
  placeholder is there) is still an error.

## [4.4.0] - 2026-11-29

### Added
- **Backups on a NAS, and moving them to another disk.** *Disco o NAS* in the menu opens
  *Disco di backup*: connected disks, NAS found on the local network by themselves (Bonjour
  `_smb._tcp`: UniFi UNAS, Synology, Macs) and an address field. macOS's own window asks for the
  NAS password (kept in the Keychain) and lists its shared folders.
- The backups can be moved there with all their history (the encrypted image is copied with
  `rsync`, resumable, checked by opening the copy and comparing the newest complete snapshot
  before switching; no backup may start meanwhile), an image already there can be adopted, or an
  empty one started with the same password. The old disk is never modified.
- On a NAS the app connects the shared folder only for a backup or a restore and disconnects it
  afterwards, so an image is never left open on a share that disappears. A scheduled backup away
  from home is skipped quietly. The menu keeps showing "protected since when" from a summary
  saved on the Mac while the NAS is disconnected. First setup on a new Mac can choose a NAS too.
- `render-destination <dir>` draws the new window's steps for layout checks.

## [4.3.15] - 2026-11-29

### Fixed
- Unpublished commits of a repository in an iCloud Documents folder are saved again when iCloud
  has removed some of its files from the Mac. git cannot download them by itself
  ("mmap failed: Resource deadlock avoided"); the backup now downloads only those object files
  and retries once. The 4.3.14 warning is gone: the repositories involved had no remote, so
  their commits had no other copy. Any failure left after the retry is still an error.

## [4.3.14] - 2026-11-28

### Fixed
- A git repository in an iCloud Documents folder whose files iCloud has removed from the Mac
  no longer makes the backup incomplete ("mmap failed: Resource deadlock avoided"). macOS
  refuses to download a cloud-only file for git's memory maps; those commits are in iCloud like
  every other evicted file the copy skips. The repository gets a warning suggesting "Keep
  Downloaded"; nothing is downloaded. Any other git failure is still an error.

## [4.3.13] - 2026-11-28

### Fixed
- iPhone/iPad apps installed on an Apple silicon Mac (for example UniFi, UniFi Access and
  WiFiman) no longer make every backup incomplete with "No such file or directory". They have
  no `Contents` folder, only a `Wrapper` and a `WrappedBundle` link; they are now listed as apps
  to reinstall from the App Store, with their real identifier and version.

## [4.3.12] - 2026-11-16

### Added
- The date and time of the last complete backup are shown large in the menu and stay visible
  during a running backup, after a stop, after an error and with the disk disconnected; older
  snapshots that only know their start time say so.

## [4.3.11] - 2026-11-16

### Fixed
- Telemetry databases that Electron apps keep next to their profile (beside `Local State` and
  `Preferences`) are recognised like the Chromium ones: not proposed, skipped at capture and
  removed from the settings. User databases are still saved.

### Added
- Cleanup can keep the last seven days (`prune --older-than 7d`) and can target chosen old
  snapshots (`--snapshot NAME`); recent, protected, missing or duplicate names are refused.

## [4.3.10] - 2026-11-05

### Fixed
- Databases included automatically by the running backup no longer appear as "Database
  non copiato" with an unnecessary "Aggiungi" button. The menu shows their automatic inclusion
  without claiming that the backup has already finished; unresolved gaps remain visible afterward.
- Confirming the folder picker now also remembers eligible databases inside the chosen folders,
  including ones saved automatically by the previous backup. No extra folders are selected,
  explicit database opt-outs are preserved, and disabling automatic inclusion is still respected.

## [4.3.9] - 2026-11-02

### Fixed
- A backup is no longer marked incomplete because a browser engine (Copilot, Edge, other
  Chromium/Electron apps) keeps its own telemetry database locked while it runs
  (`declarative_performance_observer.db`, `load_statistics.db` and similar). The automatic
  discovery no longer proposes these known internal databases, ones already in the settings are
  skipped at capture and removed from the settings at the next preparation. Any other database
  that cannot be copied, locked ones included, is still reported as an error.

## [4.3.8] - 2026-11-02

### Fixed
- The file part of a backup no longer waits needlessly while it scans. The scanner paused 5 ms
  every 50 files to be gentle with iCloud, but at background priority each pause really lasted
  about 60 ms, on top of the scan itself: on a 30,000-file test the scan alone fell from 38.6 s
  to 3.4 s and a whole backup from 46 s to 7.7 s. The pause is now a minimum time per batch
  (the shortfall is waited, nothing if the batch was already slower), so the maximum scan rate
  is unchanged. A local index of the last backup was measured and rejected: asking the disk about
  a previous file costs 0.08 ms (about 17 s for 224,000 files), not worth the added risk.

## [4.3.7] - 2026-11-02

### Fixed
- An update that arrives while a backup is running now installs as soon as that backup ends
  (finished or stopped), within about half a minute, instead of waiting for the hourly check,
  which with hourly backups kept finding the next one already running. It still never
  installs during a backup, restore, cleanup or disk compaction, and tries once per pause, so
  a failed download is not retried every 30 seconds.
- "Aggiorna" pressed during a backup now really updates when the backup ends, as the
  notification promises, even with automatic install switched off.
- An update (or a disk compaction) no longer starts while the encrypted disk is being
  compacted or opened, while a restore or an undo runs (from the menu or from the "Ripristina"
  window, which until now did not count as busy), while the encrypted disk is being created,
  or while the encryption or first-launch window is open.
- Right before replacing the app, after the download, the updater checks again that no backup
  or restore has started meanwhile (a scheduled one included); if one has, it waits for it to end.
  From then until it restarts (a few seconds) no backup, restore or cleanup can start.

## [4.3.6] - 2026-11-02

### Changed
- Applications are saved once a day instead of at every backup. The snapshots made in
  between point to the last saved copy (restore, new-Mac setup and the menu read it from
  there, and cleanup never deletes the snapshot that holds it while another points to it).
  App copies were more than half of every backup (248,000 of 470,000 entries) and about half
  of its hour. An app installed or updated during the day is saved by the next daily capture.

### Fixed
- When the encrypted disk cannot be compacted because something keeps it busy, the log now
  says what refused it.

## [4.3.5] - 2026-11-01

### Fixed
- While a backup removes old interrupted runs (minutes each on an encrypted disk), the menu
  shows a backup in progress ("Elimino i backup interrotti…") instead of the previous result,
  and "Interrompi" also ends the cleanup; what is left goes at the next backup.

## [4.3.4] - 2026-11-01

### Changed
- The preparation before every backup no longer walks all the saved folders looking for new
  databases (it took one to five minutes with 171 folders before the copy even started): it
  takes them from the check made by the previous backup, like the menu's preview, and checks
  that each one is still a plain recent file. New folders and what they hold are still found
  right now.
- The coverage check now runs inside the backup, right before the databases are saved, instead
  of at the very end: still one walk per backup. A database it finds in a saved folder (created
  since the last backup) is saved by that same backup, under the same rule the automatic
  additions follow; database files are left out of the plain copy, so it would otherwise have
  missed one more snapshot. The menu counts it in "Aggiunte da sole", and the next backup writes
  it into the settings without announcing it again. Stopping the backup during the check now
  discards the unfinished snapshot, like a stop at any point before the databases are saved.
- The cleanup of old saved worktree copies (up to 30 s of searching per backup while old
  snapshots are still being searched) runs at the end of a backup, after the copy, instead of
  before it, so the copy no longer waits for it.

### Fixed
- The real reason the interrupted backups stayed: the cleanup skipped every one of them while
  a backup was running, because it mistook the running backup's own marker for another
  backup still in use. Only another live process now keeps an old run.

## [4.3.3] - 2026-11-01

### Fixed
- Saving applications no longer reads and checks every app again at every backup. An app
  unchanged since the last backup (every file with the same identity, change time, size and
  permissions as when its copy was verified) now shares that verified copy, without reading
  its contents or checking its signature again. Before, each backup read every app about
  three times and checked its signature three times: Microsoft Outlook alone kept a backup
  busy for over 40 minutes. New or changed apps keep every check.
- Interrupted backups are really deleted. Each backup was supposed to remove runs left
  unfinished for more than two hours, but one protected item (a folder macOS guards against
  deletion, a read-only or locked entry) stopped the removal silently and the run stayed on
  the disk forever (13 on 2026-11-01). Now such folders are unlocked and removed; a file
  still shared with a good backup is never changed, and anything that cannot go is written
  to the log. Snapshots that a cleanup renamed away and failed to remove are removed too.
- The coverage check after a backup never downloads files that are only in iCloud and never
  holds the backup: on 2026-11-01 it waited 35 minutes on such a folder. Each command's output
  is also closed as soon as it ends.

## [4.3.2] - 2026-10-31

### Added
- After every backup the menu says how many items were added by themselves ("Aggiunte da
  sole: N", names on hover) and shows, read-only, what the next backup will add ("Entreranno
  al prossimo backup"). The backup applies the very same rule that produces the preview, and
  the preview never saves anything. The list is also kept in each snapshot's manifest, and
  `status` and `coverage` print it. Items added for a run that could not start (disk not
  connected) stay owed until a snapshot records them, so the next backup reports them.

### Fixed
- Choosing projects one by one in the folder picker no longer rejects the folder that holds
  them. Before, a new project created later under that folder was neither added nor shown.
  Unchecked items are still remembered; a confirmed choice also clears such a rejection left
  by earlier versions.
- The menu no longer asks to choose application data that cannot be chosen ("N percorsi non
  salvati" with everything selected): data of excluded apps (this app itself, macOS apps,
  your exclusions) and data that is excluded or unreadable is not counted. A count left in
  the status file by an older version is ignored until the next backup counts again.
- An app whose main executable is a link to a program installed elsewhere (Claude Code's URL
  handler) is listed as "non autonoma, ricreata dalla sua app" instead of failing its
  signature check and leaving every snapshot incomplete. Signature checks of ordinary apps
  are unchanged.
- Saved copies of deleted worktrees are found by their `.git` marker wherever they sit in a
  snapshot, not only below `GitHub/worktrees`, and removed under the same safety checks
  (same Mac, main repository still present under the home folder, exact live source absent
  and its place reachable, destination lock held, audit record). Snapshots made before
  4.3.0 are searched once, in short steps (at most 30 s per backup, at low disk priority,
  cancellable, resumed where it stopped) and the result is remembered; `cleanup-worktrees`
  searches them all again. While a step runs the menu can look idle for a few seconds
  before the backup starts.
- A saved copy of a deleted worktree that holds files git ignores and that are not caches
  (exports, local helpers: they are in no commit and may exist nowhere else) is never
  removed. It is kept, remembered in the snapshot's manifest and listed by
  `cleanup-worktrees`; so is a copy git cannot examine. Caches their tool rebuilds
  (`__pycache__`, `node_modules`, `.venv`, `.build`, `DerivedData`, …) do not count.

## [4.3.1] - 2026-10-31

### Fixed
- Application copies preserve the permissions of internal symbolic links even when the
  backup starts with restrictive permissions. Integrity and signature checks remain
  enforced; live source files and files shared with older snapshots stay unchanged.

## [4.3.0] - 2026-10-30

### Added
- Manual and scheduled backups automatically include newly discovered safe tool settings,
  active folders and projects. Consistent SQLite copies cover newly included project data
  from the first run; PostgreSQL remains explicitly configured.
- The File restore tab opens a native folder browser with breadcrumbs and a chronological
  snapshot selector. Move through time without losing the folder, preview and restore one
  file or the whole folder, then undo. Layered time transitions respect Reduce Motion.
- Obsolete linked-worktree copies are removed when their exact source is gone and the main
  repository is still present. Maintenance holds the backup lock and records each removed
  path, allocated size, time and reason. `cleanup-worktrees` runs the same cleanup immediately.

### Changed
- Automatic inclusion preserves explicit exclusions, ignored folders, partial selections and
  picker opt-outs. Credentials, private agent data, cloud folders and temporary worktrees
  are not newly selected. `[coverage] auto_include = false` disables automatic additions.
- Linked worktrees and conventional worktree containers stay out of future file snapshots,
  including with older configuration files. Main repository history remains protected.
- File browsing uses complete snapshots only; the existing search and topic recovery stay
  available. Restored Desktop copies remain the default, with a preview before any write.

### Fixed
- Project database discovery and SQLite capture resolve sandbox and home paths consistently.
- A configuration edited during automatic discovery is not overwritten by an older copy.
- Failed worktree cleanup is logged and retried without preventing subsequent backups.

## [4.2.0] - 2026-10-28

### Added
- Every backup discovers installed applications and saves portable bundles with their
  versions, internal framework links, signatures and explicit local-data coverage.
  App Store, system-dependent and external-link apps retain clear reinstall instructions.
- "Applicazioni dal backup" in Nuovo Mac and `new-mac --stage app` recover selected copies
  without overwriting existing apps or launching them. Independent undo preserves changed
  apps and moves unchanged restored copies aside.
- "Dati delle applicazioni" offers recognized preferences/support paths as explicit,
  off-by-default choices. Protected containers, Keychain and login exclusions stay intact.
- Opt-in PostgreSQL 17 cluster backups use verified full and native incremental copies,
  with retained dependency chains, selective database export and missing-only recovery.
  Logical per-database dumps remain the default.

### Changed
- Failed application copies prevent a snapshot from being marked complete. Unchanged app
  files deduplicate against older snapshots after a content check, never against live apps.
- App archives use the existing reserved `_rustymacbackup` namespace, leaving ordinary
  folders such as `_apps` available to normal file recovery.
- Application undo checks installation identity as well as contents, leaving an identical
  replacement from another installer untouched.

### Fixed
- Scheduled backups refresh stale executable registrations only while idle, preserving
  the current schedule and retrying an unavailable destination instead of interrupting work.
- Source scanning ignores regenerable queue bookkeeping, preserves filesystem-root
  ancestry checks and tolerates only entries that actually disappeared during traversal.

## [4.1.22] - 2026-10-21

### Added
- "Avvia al login" opens a native configuration window with direct activation,
  approval instructions, retry and cancellation, independently of backup schedules.

### Fixed
- A failed macOS login-service lookup no longer disables activation or incorrectly says
  that the installed app is missing. **Riprova attivazione** explicitly retries registration
  from the same window, without changing anything merely by reading the status.
- Registration errors and unchanged lookup failures remain visible. A retry is shown as
  active only when macOS confirms it; pending approval still requires the user's consent.

## [4.1.21] - 2026-10-20

### Fixed
- Login startup is configured in a dedicated app window, not an unexplained visit
  to System Settings. Activation registers the app directly; only a real pending
  macOS approval exposes the settings action, with instructions that remain available.
- Returning from System Settings or checking again shows the actual result. Pending
  approval is never shown as active, and failed changes can be retried in the same window.

## [4.1.20] - 2026-10-20

### Added
- "Avvia al login" in the app menu lets you enable or disable macOS login startup
  without changing automatic backup schedules. It shows the current system setting
  and directs you to System Settings when macOS requires approval.

## [4.1.19] - 2026-10-18

### Fixed
- A child file or directory deleted between listing and scanning no longer makes
  an otherwise successful backup incomplete. Only explicit missing-entry errors are
  tolerated; permission, disk and unknown errors still prevent a false complete result.
- Metadata inspection uses the same error distinction instead of treating every
  failed existence check as a normal deletion.

## [4.1.18] - 2026-10-18

### Fixed
- Deleting a configured file or folder no longer marks an otherwise successful backup
  incomplete. New files and subfolders inside configured sources are included automatically,
  without changing the selection; deleted files stay deleted on the Mac and remain
  recoverable from retained older snapshots.
- "Esegui ora" and "Riprova" read the current saved configuration without overwriting
  it with the source list cached at launch. Only confirming the folder picker changes
  the source selection; a missing or unreadable configuration stops with an explicit error.
- Regenerable local CI queue files and GitHub Actions runner diagnostics, temporary
  files, downloaded tools and action copies are excluded even with an old configuration.
- A failed copy is still reported as an error, but no longer counts as a source
  disappearing after a successful save. The emergency guard remains active for files
  that disappear after a successful copy or hard link.

## [4.1.17] - 2026-10-18

### Fixed
- Deleting a configured file or folder no longer marks an otherwise successful backup
  incomplete. Missing sources remain recorded without changing the configuration, so a
  recreated folder is automatically backed up again; older snapshots retain deleted files
  according to the existing retention policy.
- Source inspection distinguishes missing paths from permission and other filesystem
  errors. Unreadable sources, disconnected source disks, no remaining sources and unexpectedly
  large drops in file counts still prevent a false complete result.

## [4.1.16] - 2026-10-12

### Changed
- File recovery opens first and explains search, version selection, preview and confirmation.
  Search includes retained older snapshots, including files absent from the latest backup.
  Recovery defaults to a separate Desktop copy; changing the destination clears the preview.
- During backup, the menu shows the sampled filename prominently and its folder beneath
  it, with the full path available on hover. Startup and finalization messages remain
  messages, not filenames.
- While the menu is open during backup, progress refreshes once a second from the existing
  status file. Closing the menu or leaving the backup stops those extra reads; hidden-menu
  polling, backup writes and copy-worker limits are unchanged.

### Fixed
- Opening the backup folder and starting a restore require both the physical disk and backup
  destination to be mounted. Actions also check availability again on click, reject stale
  cached state and remain disabled while the encrypted store opens or the disk is ejected.
- Restore availability follows the configured destination, not another attached backup disk.
  Local restore undo remains available without the backup disk.

## [4.1.15] - 2026-10-12

### Fixed
- Restore discovery includes hidden mounted volumes, so "Ripristina" remains available
  when backups are inside the encrypted store. The same discovery serves the menu and
  advanced snapshot picker; older snapshots remain accessible for recovering deleted files.
- Backup contents, retention, encryption and restore-write safeguards are unchanged.

## [4.1.14] - 2026-10-11

### Fixed
- "Espelli disco" now works when Microsoft Defender holds the disk. Its data-loss
  prevention keeps any external volume busy a few seconds after files are written and never
  lets go (measured on throwaway disks). When macOS itself names Defender (`dlp_agent` or
  `wdavdaemon_enterprise`) as the only holder and no backup is running, the app flushes
  pending writes, retries normally, then closes the volume forcibly. A real program
  using the disk is never forced: the disk stays protected and the program is named.
- An encrypted image attached but not mounted (an interrupted check) no longer keeps the
  disk busy: it is detached before ejecting.
- "Esci" closes the encrypted volume before quitting, with the same rules. Left open,
  it kept the disk busy after the app had quit. It does not close the volume while a backup
  runs, nor when a newer copy takes over after an update. After a refusal, a second "Esci" quits anyway.

## [4.1.13] - 2026-10-11

### Added
- The menu says when the next automatic backup starts ("Prossimo backup automatico:
  oggi alle 16:00") and what it needs: wall power (it is skipped on battery) and the
  disk connected. A switched-off schedule says so; an interval with no fixed clock time
  is not given an invented one.

### Fixed
- While the encrypted volume is being opened and checked, the menu says so instead of
  "Disco di backup non collegato".
- When macOS names the program refusing an eject, the menu says it in plain words
  instead of raw system text. For Microsoft Defender's data-loss prevention it explains
  what to do (shut the Mac down to unplug safely, ask IT). Measured on throwaway images:
  dlp_agent keeps any external volume busy a few seconds after files are written to it.
- Long system errors are no longer cut in the middle of a word.

## [4.1.12] - 2026-10-11

### Fixed
- The encrypted volume now closes with `diskutil eject` on its own image device
  (`hdiutil detach` is deprecated). When macOS refuses, the message names the process
  that refused, such as Microsoft Defender (dlp_agent), instead of "Nessun processo
  identificato". Lsof cannot see processes of other users. Nothing is forced.
- After a refused eject the app no longer reopens the volume you just asked to close.
- A backup refuses to start when the encrypted volume is still mounted but its physical
  disk is gone (pulled out after a refused eject): nothing is written and no old snapshot
  is pruned. Backup contents, restore and force policies are unchanged.

## [4.1.11] - 2026-10-11

### Fixed
- Active backup phases without a known percentage use a native activity indicator
  instead of an empty, static ring. This signals activity, not measured completion.
- Finalization reports repository and database counts, snapshot completion,
  environment capture and coverage checks as they actually begin. Each step shows
  its elapsed time, not a guessed countdown. Terminal states stop showing the timer.
- Backup contents, restore safety and disk-ejection policies are unchanged.

## [4.1.10] - 2026-10-11

### Fixed
- The menu distinguishes an active backup's final phase from completion and explicitly
  says whether a backup is still running. Finalization is not a safe-to-unplug result.
- A completed backup shows its finish time, using matching terminal status or the
  complete snapshot's manifest. Old snapshots with no finish time label their start
  time as a start, never as completion. Protection freshness still uses snapshot time.
- Idle, cancelled and failed status files no longer describe a residual finalization
  phase as active progress. Backup, restore, stop and disk-ejection policies are unchanged.

## [4.1.9] - 2026-10-10

### Fixed
- Physical-disk ejection now retains the actual macOS refusal, including errors
  written to standard output, instead of guessing that Finder is the cause.
  Unidentified holders remain explicit; failure always says not to unplug.
- Ejection commands capture and drain their output and have a 120-second deadline,
  rather than waiting indefinitely. Exit zero without an observed unmount remains
  a failure. Existing command targets and indexer-only force policy are unchanged.
- Encrypted-store closure shares the bounded command-error formatter and also
  preserves a refusal reported on standard output.

## [4.1.8] - 2026-10-09

### Fixed
- Failed encrypted-store closure now preserves the actual macOS command error
  instead of implying that a backup is still running. Known holder names and
  unidentified holders are distinguished; failure still says not to unplug.
- Existing normal-close deadlines, explicit-force fallback and indexer-only
  ejection policy are unchanged. A volume that remains open after failed closure
  prevents physical ejection.

## [4.1.7] - 2026-10-09

### Fixed
- Physical-disk recovery-app maintenance no longer keeps a completed backup's process
  and destination locks occupied, preventing subsequent hourly jobs from starting.
  The installed menu-bar app refreshes that copy separately when idle.
- Recovery-app refreshes serialize without waiting, use unique staging directories,
  and preserve the previous copy if copying or replacement fails. The copy command
  has a 60-second deadline; filesystem metadata and rename operations have no hard deadline.
  Writable stale mountpoint directories are rejected before copying.
- Homebrew and editor-extension inventory commands drain their output while running
  and have deadlines, rather than blocking finalization indefinitely on a full pipe.

### Changed
- CLI-only backups still include the app in their environment snapshot but no longer
  refresh the unencrypted app at the physical disk root; that maintenance requires
  the installed menu-bar app.

## [4.1.6] - 2026-10-08

### Fixed
- Eject keeps the menu open, shows encrypted-store closure and disk ejection progress,
  and keeps a visible success or failure result with retry and dismissal. Success is
  confirmed only after the physical volume is no longer mounted.
- Conflicting menu actions, automatic store opening and status reads wait for ejection.
  Unknown encrypted-store holders no longer qualify for forced closure.
- The encrypted-store compaction regression checks the complete 300 MB fixture and
  measures reclaimed space from before deletion, including blocks already returned by
  newer image drivers before compaction starts. The recovery threshold is unchanged.

## [4.1.5] - 2026-10-08

### Fixed
- Background store-open, eject, restore and undo callbacks capture immutable results
  and their own weak app reference. This removes Swift concurrency diagnostics on
  the macOS 14 release toolchain without changing notifications or restore behavior.

### Changed
- App and test builds treat compiler warnings as errors, locally and in CI, so a
  release cannot silently pass with diagnostics that become errors in Swift 6.

## [4.1.4] - 2026-10-08

### Changed
- Backup tasks and the scanner run at background CPU priority with four copy workers.
  Disk I/O remains low priority on AC as well as battery; a schedule's stricter policy
  is preserved and the previous process policy is restored when the backup ends.
- Exclusion patterns are compiled once and path characters are shared across matching
  rules. Files no longer undergo directory-pruning checks, and multi-component rules
  no longer try to match individual components.
- Each snapshot shares a thread-safe cache of successfully prepared destination
  directories. Previous-file comparison reads POSIX metadata directly rather than
  building Foundation attribute dictionaries; symlinks are never reused as files.

### Fixed
- Disk I/O policy uses the SDK's disk-type constant instead of an incorrect hardcoded
  value; setting failures are reported instead of silently ignored.

- Restore undo folders no longer make otherwise successful backups incomplete when
  removed. They are mandatory exclusions even with older configurations; excluded
  source roots are filtered before existence checks and manifest recording.
- Hourly schedules use fixed calendar times instead of drifting with backup duration.
  Existing compatible interval schedules migrate only while idle; daily times,
  wrappers and arbitrary custom intervals are preserved.
- Progress no longer invents a total or countdown during discovery. Counts reflect
  completed workers; known-total copy estimates include hard links, and final checks
  display their own phase. Restore and cancellation retain distinct progress.
- Exclusion matching no longer allocates a character-by-character matrix for every
  rule and file. Matching preserves Unicode characters and path separator boundaries,
  with differential tests against the previous algorithm.
- Encrypted-store tests use their own state directory, so a running compaction cannot
  block a test or have its lock and recovery markers changed by the test suite.
- Package staging files, including the component property list, are removed together
  when packaging ends or fails.
- Schedule migration holds the same operation lock as a backup, including rollback,
  so a newly starting backup cannot be interrupted between the idle check and reload.

## [4.1.2] - 2026-10-07

### Fixed
- **"Interrompi" now stops a scheduled backup too.** A backup started by the schedule runs in
  its own process, which the menu never reached: the panel stayed on "Interrompo il backup…"
  for minutes. The menu now sends it SIGTERM, and the backup handles it like the in-app stop
  (snapshot closed as incomplete within seconds). Checked with a real 20 000-file run.
- **The encrypted store is detached, not only unmounted,** when closed (`hdiutil detach`): it
  no longer stays attached to the system after an eject.
- **Eject is no longer blocked by the antivirus**: Microsoft Defender scanning the store is
  treated like Spotlight (read-only, safe to close).
- **Compaction on stores made by `diskutil image`**: `hdiutil compact` does not support them;
  closing and reopening the store gives the freed space back, so that is what happens there.

### Changed
- **The installed app is copied, unencrypted, to the top of the backup disk** (at launch, when
  the disk is attached and after each backup, only when the version changed), ready to be
  reinstalled on a new Mac. Before, with an encrypted store it ended up inside the store.

## [4.1.1] - 2026-10-07

### Added
- **Freed space goes back to the disk.** Deleting old snapshots inside the encrypted store did
  not shrink it on the disk. Now, when snapshots are deleted, the app compacts the store once
  nothing is running (close, `hdiutil compact`, reopen) and says how much came back. A
  scheduled backup that starts meanwhile waits for the next round instead of colliding.
- **Disk pulled out without ejecting:** the store remembers it was open; if it disappears
  without being closed in the same boot, it is checked with `diskutil verifyVolume` when
  reopened (and repaired if needed). Nothing is written into a store that fails the check.
  A restart or shutdown is a clean close and triggers no check.

## [4.1.0] - 2026-10-07

### Added
- **Backups encrypted by the app, whatever the disk.** Snapshots go into an encrypted APFS disk
  image (AES-256) on the backup disk, opened automatically before each backup and closed before
  ejecting. Password chosen by the user (at least 10 characters), kept in the login Keychain
  (read through `/usr/bin/security`, so updates and scheduled backups never prompt), typed once
  on a new Mac. New setups are encrypted from the first backup; existing ones get a *Cifra*
  card in the menu (old unencrypted snapshots are left untouched).
- **Credentials can be backed up** once the backup is encrypted: SSH keys, `gh` and other
  tokens are offered one checkbox each, so a new Mac is usable straight away.
- **New Mac, other user name:** restored text files and property lists get the old home
  (`/Users/olduser`) replaced by the new one; services look for their program at the new path.
- On a new Mac, the first screen finds an encrypted backup on the attached disk and opens it
  with its password.

### Fixed
- Review fixes before release: passwords with accents or spaces at the ends are stored
  base64-encoded (macOS printed them back as hex); the Keychain is written before the image
  is created; free space is checked on the physical disk under the encrypted store; eject
  never forces the store closed while something uses it; the store is opened off the main
  thread; a disk that already holds a store is reopened with its password, not refused; a
  new Mac keeps backing up into the store it opened; newlines refused in passwords.
- **A locked Keychain never shows a dialog**: checked silently first; the scheduled backup
  says "Portachiavi bloccato" and retries later instead of waiting for a password window.
- **"Backup disk is NOT encrypted" at every backup, on an encrypted disk.** The check ran
  `diskutil info` on the backup folder (not a disk) and looked for "FileVault: Yes" with one
  space. Now it asks the file system about the volume itself.

### Docs
- README: why each excluded path is excluded and how it comes back on a new Mac; encrypted
  backups; restoring to another user name.

- README screenshots of the menu and of the first launch, made from sample data
  (`MB4D_DEMO=1 MacBackup4Dev render-menu|render-onboarding <dir>`): never a real disk,
  folder or database.

## [4.0.3] - 2026-10-07

### Fixed
- **The app on the backup disk is kept current.** It was copied to the top of the backup
  folder once and never again (a real disk still offered RustyMacBackup 2.7.2 next to 4.0.0).
  Now it is replaced whenever its version differs (copy beside, then rename), and this app's
  older copies and installers are removed from that folder.
- VS Code extensions are listed also when VS Code lives in a folder of Applications
  (`/Applications/Dev`) or its command is in `~/.local/bin`; global npm packages are listed
  even when `npm ls` exits with a warning.

### Docs
- README: release badge always shows the latest version; where the app copies on the backup
  disk are and what they are for.

## [4.0.2] - 2026-10-07

### Fixed
- **Only one copy in the menu bar after an update.** 4.0.1 asked the older copy to quit with
  an Apple event, which macOS blocked silently: two icons stayed. Now the new copy announces
  itself with a distributed notification received even in the background
  (`.deliverImmediately`, a menu-bar app is never frontmost). An idle older copy quits; an
  older copy in the middle of a backup, restore or cleanup stays and the new one quits.
  Both cases checked on a real Mac with `MacBackup4Dev relaunch-test`.

## [4.0.1] - 2026-10-07

### Fixed
- **The app comes back after an update.** It was relaunched by a helper process that macOS
  closes together with the app, so 3.3.0 installed 4.0.0 and never restarted. Now the new copy
  is started by macOS (LaunchServices), the old one quits only once the new one is running,
  and a new copy asks any older one to quit (never a backup running from the command line).
  Checked on a real Mac with `MacBackup4Dev relaunch-test`.
- **Your edits to config.toml are no longer undone.** *Aggiungi* / *Ignora* on a coverage
  warning and *Esegui ora* saved the copy of the config loaded at launch, silently dropping
  anything changed in the file since. They now re-read the file first.
- **The advanced restore no longer replaces your config.** At the end it generated a fresh
  default config over the existing one; now only when there is none.

## [4.0.0] - 2026-10-07

### Changed
- **Renamed MacBackup4Dev** (was RustyMacBackup): app, command, menus, config folder
  (`~/.config/macbackup4dev`), data folder (`~/.local/share/macbackup4dev`), LaunchAgent
  (`com.roberdan.macbackup4dev`), GitHub repository. Everything moves by itself: folders are
  moved with a link left at the old place, the schedule moves to the new label (only when no
  backup is running), a 3.x app renames itself, the 3.x pkg app is removed by the 4.0 pkg.
  Unchanged on purpose: the bundle identifier, everything on the backup disk, past undo data.
  3.2+ updates to 4.0 by itself through a signed `RustyMacBackup-4.0.0.app.zip` bridge.

### Added
- **First launch finds the developer environment by itself** and lets you choose: projects per
  folder (with repository counts), terminal and shell, Git and SSH, editors and IDEs
  (JetBrains settings without plugins, Neovim, Helix, Windsurf, VS Code snippets), AI
  assistants, languages, cloud and containers, every `~/.config` tool one by one, local
  Postgres databases, macOS settings. Credentials are listed apart and never pre-selected;
  test databases are not proposed; cloud folders are never walked. Then disk, schedule, first
  backup. `MacBackup4Dev scan` shows the same in the terminal.
- **"Questo è un Mac nuovo"** on the first screen when a backup disk is attached: straight to
  the guided restore.
- **New Mac as onboarding:** two new first phases. *Strumenti di base* checks Apple's developer
  tools and Homebrew and starts their installers (Apple's window / Terminal with the official
  command). *Programmi* lists every program of the old Mac — Homebrew formulae, apps and taps,
  App Store apps, VS Code extensions, global npm / uv / pipx / cargo packages — each with its
  own checkbox, already installed ones marked, search, install one at a time (a failure never
  stops the others). Replaces the all-or-nothing `brew bundle` phase.
- Every backup now also saves the global npm, uv, pipx and cargo packages and the apps kept in
  `/Applications` subfolders.

### Fixed
- The first-launch scan took 2.5 minutes on a real home (folder sizes measured again at every
  level): now 0.4 s, sizes measured only for what was chosen, and cached.
- Warp's settings path (`~/.warp`, `dev.warp.Warp-Stable`); our own undo folder is no longer
  proposed as configuration; `~/.config` is no longer taken whole (it held `gh`'s token).

## [3.3.0] - 2026-10-07

### Added
- **"Nuovo Mac" a tappe.** The restore of a whole Mac is split into small phases run one at a
  time, in a safe order: documents, repositories, databases, one phase per tool (Warp, Claude
  Code, Copilot, Git e SSH, …), other configurations, shell, Homebrew, services. Each phase
  has a preview, is recorded, and can be undone on its own (`new-mac --undo <id>`). The
  window marks the next phase and suggests a restart after the shell and the services.
- **The shell phase checks itself:** after restoring, a fresh login shell must start and
  finish within 20 s; if it hangs or dies the phase undoes itself.
- **Services (LaunchAgents) are off by default, one toggle each.** Turning one on starts it,
  watches it for a few seconds and, if it exits with an error or crashes, stops it and moves
  its file aside (never deleted). *Spegni* turns it off the same way.

### Fixed
- **Nothing that starts at login is copied by a file restore any more**: LaunchAgents,
  LaunchDaemons, login items, the old Mac's `com.apple.*` and per-host (`ByHost`)
  preferences. Before, *Configurazioni e file* and the *Servizi automatici* topic copied every
  LaunchAgent at once, and all of them started at the next login (scar 2026-10-06: after the
  reboot the Mac did not get back to a usable login). The *Servizi automatici* topic is gone.
- *App del vecchio Mac* now finds apps kept in folders (`/Applications/Dev`, `/Applications/AI`).
- Apps you do not want back are no longer listed as missing: *Non mi servono* in the window,
  or `ignore_apps` under `[coverage]` in config.toml.

## [3.2.0] - 2026-10-07

### Added
- **Automatic, signed updates.** The app checks GitHub at launch and every 6 hours and
  installs new versions by itself when no backup, restore or cleanup is running, then
  relaunches and notifies. Every update archive is signed by the release workflow (Ed25519,
  Sparkle-style `.sig`); the app installs nothing unsigned, signed by another key, older than
  itself, of another app or failing `codesign --verify`.
- The footer shows the version and the update mode; its menu has *Cerca aggiornamenti ora* and
  *Installa automaticamente* (on by default).
- Releases carry `.sig` files, `SHA256SUMS.txt` and notes taken from this changelog.

### Changed
- The app is replaced with two renames in `/Applications` (rollback if the second fails)
  instead of an `rsync` over the running bundle.
- The pkg installer gives the app to the logged-in user, so later updates need no password,
  and restarts only the menu-bar app (a running backup is left alone). It no longer opens
  the Full Disk Access settings, which the app does not need.
- The `.app.zip` is made with `ditto`, which keeps the code signature intact.

### Upgrading from 3.1.x
- Install the 3.2.0 pkg once by hand (3.1.x cannot verify signatures and was installed by
  the administrator). From 3.2.0 on, updates are automatic.

## [3.1.3] - 2026-10-07

### Fixed
- **The menu popover was still clipped on every side.** The 3.0.2 fix did not work in the real
  app: the popover's controller wrapped a SwiftUI hosting controller and never passed its
  size on, so the popover stayed at macOS's default 320×320 whatever it contained. The
  popover's controller is now the hosting controller itself; measured on the real popover:
  380×432 with the disk absent, growing to 380×477 when a backup starts.

### Added
- `measure-menu` (debug): opens the real popover and prints its size against the size its
  content needs (`OK` / `TAGLIATO`). `render-menu` only draws the content, so it cannot
  catch a popover that is too small.

## [3.1.2] - 2026-10-07

### Fixed
- **Espelli disco is safe.** It refuses while a backup is running (also one the schedule
  started on its own) instead of forcing the unmount under it. When the disk is busy it says
  which apps hold it (e.g. "Finder, CleanMyMac_5"); it forces the unmount only when nothing
  but Spotlight's indexers is left. Messages in Italian.

## [3.1.1] - 2026-10-07

### Fixed
- The coverage audit no longer suggests linked git worktrees: they are temporary (a job's
  worktree was added, then deleted during the backup, making it incomplete) and their
  commits are already saved through the main repository.
- Build and test scripts find Xcode wherever it is installed (e.g. `/Applications/Dev`), not
  only in `/Applications`.

## [3.1.0] - 2026-10-07

### Changed
- **New look for the menu popover**: a deep dark panel lit by the state colour, one large
  ring that answers "am I protected?" (a full green shield; the live percentage while a
  backup runs; orange or red when something needs attention), stat pills (files, repos with
  saved commits, databases), a glowing 14-day strip, a gradient primary button and tiles
  with coloured icons for the other actions.
- Numbers use thousands separators; the file count is no longer repeated.
- `.DS_Store` files are no longer tracked in the repository.

## [3.0.2] - 2026-10-07

### Fixed
- **The menu popover was clipped** (header and last rows cut) once a backup started: it kept
  the size it had when it opened. It now follows its content.
- More breathing room: 16 pt margins, aligned menu rows, visible problem cards, "Ultimo
  completo: …" while a backup runs, no misleading copy speed (most files are hard-linked).
- Incomplete reasons no longer mention internal files.

### Added
- `render-menu <dir>` (debug): draws the popover in its main states to PNG files, to check
  the layout without clicking the menu bar.

## [3.0.1] - 2026-10-07

Found on the first morning of real use.

### Fixed
- **The folder picker silently rewrote the source list.** It showed only the folders discovery
  knows, so confirming it dropped every other configured folder (the Obsidian vault, the CI
  runners, folders added from the coverage audit). Every configured folder is now listed
  under *Le tue cartelle*.
- **"Tutti" selected credentials** (the SSH private key, `.npmrc`, Azure sessions, the GitHub
  CLI token) into a backup on a disk the app itself reports as unencrypted. Items marked
  sensitive are now only ever chosen one by one.
- **"Esegui ora" no longer goes through the picker**: it backs up the current configuration.
  Choosing folders is the separate *Scegli cosa salvare…*.
- Starting a backup while another one runs (the nightly run, a second click) is no longer
  reported as a failure: the menu shows the running backup.
- The coverage audit suggested credentials (`~/.azure`), parked copies (`_name`),
  browser-profile and tool-internal databases (`~/.codex`, Atuin, Playwright profiles). It
  now suggests only folders and project databases worth backing up.
- Engine error messages are in Italian.

## [3.0.0] - 2026-10-06

Rewritten after a real reinstall on 2026-10-06, where restoring a Mac from these backups
took a whole day and lost data. Every item below fixes something that happened that day.

### Added
- **Verified snapshots.** Every snapshot carries `_rustymacbackup/manifest.json`: files
  found vs copied, copy errors, unreadable folders, saved commits and databases. A snapshot
  with any of these problems is marked **incomplete**: it is never the default for a
  restore and never counted as "protected". Older snapshots show as *non verificato*.
- **Unpublished commits survive.** For every git repository in the backed-up folders a
  `git bundle` keeps exactly the commits not on any remote (plus the stash), with branches,
  upstreams and worktrees recorded. `.git/objects` is still not copied.
- **Databases.** `[databases] sqlite = [...]` are copied with SQLite's online backup API;
  `[databases] postgres = [...]` are dumped with `pg_dump -Fc`.
- **Coverage audit.** After each backup (and with `coverage`), folders changed in the last
  30 days that no source covers, and SQLite files that are not copied, are reported in the
  menu with *Aggiungi* / *Ignora*. `[coverage] ignore = [...]` silences one for good.
- **Restore by topic** (Warp, Terminale e shell, Claude Code, Copilot, Git e SSH, Editor,
  Font, …; more via `[topics]`), **by file** with every distinct version across snapshots,
  and **Nuovo Mac**: login/app checklist, configuration (only missing files), repositories
  cloned on the same branch and commit with unpublished commits and local edits back,
  databases, Homebrew, chosen LaunchAgents. Everything previews first, writes each file next
  to its target and renames it into place, and can be undone file by file (created files
  included).
- New window **Ripristina** (Argomento / File / Nuovo Mac) and CLI commands `snapshots`,
  `coverage`, `versions`, `find`, `topics`, `restore-topic`, `restore-file`, `undo`,
  `new-mac` (all preview without `--yes`).
- Notifications say *Backup completo* or *Backup incompleto* (with the reason), also for
  scheduled runs.

### Changed
- **Menu redesigned, all in Italian.** First line: protected or not, counting only complete
  snapshots ("Protetto · ultimo completo 2 ore fa"); then problems with the button that fixes
  them; a 14-day strip; *Esegui ora* / *Ripristina…*. Speedometer removed.
- **Retention never deletes the 3 newest complete snapshots**, and pauses entirely when the
  newest snapshot looks like a new or emptied Mac (far fewer files than the last complete
  one). The manual cleanup protects complete snapshots too.
- Build scripts use the full Xcode when the Command Line Tools lack the SwiftUI macro plugin.

### Fixed
- The file queue between scanner and copy workers used `bufferingNewest(256)`, which drops
  waiting files when scanning runs ahead of copying. It now never drops (bounded by a
  semaphore). The 6 October snapshot was missing ~80% of its files, evenly across folders.
- Paths under a symlinked parent (`/var` → `/private/var`) were stored flat by file name:
  files with the same name could overwrite each other inside a snapshot.
- Restore skipped nothing internal: `_rustymacbackup` and Finder litter are no longer offered.
- Undo removes the files a restore created, not only the ones it replaced.
- `brew bundle --no-lock` (removed from Homebrew) no longer breaks the Homebrew restore.
- VM/container disk images (`.colima`, `.lima`, `.orbstack`) excluded (recovered change).
- Pre-release review: undo never deletes or overwrites a file changed after the restore;
  a repository git cannot read, a folder that disappeared, or an unreadable folder make
  the snapshot incomplete; unpublished commits are judged against each remote's default
  branch, so their bundle applies to a fresh clone even after a squash-merge deleted the
  branch; detached HEAD saved; retention keeps the complete snapshot of each slot; restore
  leaves symlinks and folders of another type alone; `--to` and `.`/`..` paths normalised;
  external commands cannot hang (SIGKILL after the grace period, no blocking final read).

## [2.6.0] - 2026-09-24

### Added
- **Libera spazio…** in the menu and `prune --older-than 1m|6m|1y` in the CLI:
  one-time manual cleanup with a preview (destination, cutoff date, count, free space)
  and explicit confirmation. The CLI previews unless `--yes` is given. After deletion the
  space actually freed is reported, measured on the disk (hard-linked data shared with kept
  snapshots frees nothing). The most recent snapshot is always kept.
- Backup, restore and cleanup share a destination lock; interrupted deletions stay in a
  hidden `.deleting-*` folder instead of looking like a valid snapshot.
- Known regenerable caches (`node_modules`, `.venv`, `__pycache__`, `DerivedData`,
  `target/debug`, …) are always excluded, also with old configs and explicit sources.

### Fixed
- Menu popover resizes with its content (the disk-space line no longer hides under
  **Start Backup**); cleanup shows its real phase (checking, awaiting confirmation,
  deleting) and disabled rows look disabled.
- Multi-component exclusions (e.g. `.git/objects`) now match inside nested repositories.
- Unit tests no longer write into the app's real log file.

## [2.5.1] - 2026-09-22

### Changed
- Recognized Rights Management protected documents are excluded by default across formats,
  before copies or hard links, on all destinations. Ordinary Office documents remain included.
  Detection uses protected-container extensions and local CFB/PDF metadata, not decryption.
- Added a separate **Includi file protetti (Rights Management)** switch, independent
  of **Tutti** and **Nessuno**. Starting a backup saves the preference for later runs.
- Replaced label-based DLP settings with `[protection] include_rights_managed_files = false`.
  The detector does not predict separate endpoint policies (such as blocking unlabeled USB copies).
- Reports distinguish recognized protection from inspection failures. Failure to save the
  preference is visible and prevents starting the backup. Existing snapshots are untouched.

## [2.5.0] - 2026-08-30

### Added
- **Hidden home folders are backed up by default** — discovery no longer depends on a
  hand-written list of ~70 tools, which silently missed roughly 40 dot-directories on a
  working machine (`.codex`, `.copilot`, `.agents`, `.gbrain`, `.docker`, `.terraform.d`,
  `.gnupg`, …). Every hidden entry in the home directory is now a candidate, so a tool
  installed tomorrow is covered without editing any list. The curated candidates stay: they
  still carry the parts of `~/Library` that are configuration but not hidden.
- **Two-pass "configuration, not data" filter** — first by name (package registries, model
  stores, caches, logs, browser profiles, `node_modules`, timestamped `.bak-*` copies), then
  by size: a folder still over 200 MB is opened, and the oversized part inside it is added to
  the exclusion list rather than the whole folder being dropped or the whole folder being
  copied. On the author's Mac this turns 74.7 GB of hidden folders into ~8 GB of actual
  configuration.
- **Credential-bearing folders are detected but off by default** — `.ssh`, `.gnupg`, `.aws`,
  `.azure`, `.docker`, `.npmrc` and friends are marked sensitive by the dynamic scan, so the
  generated configuration leaves them out and the existing opt-in path is unchanged.

### Changed
- **Size is measured net of the exclusions** — a folder that is only large because of its
  cache counts as small. Without this, a 1.1 GB skill checkout whose bulk was `node_modules`
  was treated as data and enumerated file by file.
- **Listing no longer measures anything** — `discover` and the selection tree return in
  milliseconds instead of a minute; the tree walk happens only when a configuration is
  generated.

### Fixed
- **`ExcludeFilter` was quadratic in patterns** — single-component literal patterns are now a
  set lookup per path component instead of a glob run per pattern. This is on the hot path of
  every backup, not just discovery: roughly 2× faster on a large tree.

## [2.4.0] - 2026-08-25

### Added
- **Version in the popover header** — read from the running bundle rather than written as a
  literal, so what the UI claims and what is installed cannot disagree. A `swiftc` build with
  no bundle shows `dev`, which is the truthful answer there.

### Fixed
- **Popover stayed open when clicking another app** — `behavior = .transient` was already set,
  but this is an `LSUIElement` agent that never becomes active, so a click belonging to a
  *different* application is never delivered to it and the popover simply hovered over whatever
  the user had moved on to. A global mouse-down monitor, installed while the popover is shown
  and removed in `popoverDidClose`, sees exactly the events `.transient` cannot. Clicks inside
  the popover are still `.transient`'s job, which is why the monitor is global and not local.

## [2.3.0] - 2026-08-25

### Added
- **Endpoint DLP guard** — on a Mac managed with Microsoft Purview, copying an *unlabeled*
  Office file to removable media is vetoed by the endpoint agent: `copyfile()` returns `EPERM`
  and macOS raises a modal justification dialog. During an unattended hourly backup nobody
  answers it and the file is never copied. `DLPGuard` now decides before the copy is attempted,
  so the dialog never appears. A file is skipped only when the destination is removable media,
  the file is an Office document, *and* it carries no MIP sensitivity label (read from
  `docProps/custom.xml` in the OOXML package).
- **`[dlp]` config section** — `skip_unlabeled_office` and `skip_when_label_unknown`, both
  defaulting to true. The TOML parser now understands booleans at all, which it previously did
  not.
- **`dlp_skipped` report category** — skipped files are counted in `status.json`
  (`files_skipped`) and named in `errors.json`, kept apart from real errors so a skip never
  inflates the error total. A file absent from the backup is always explainable.

### Fixed
- **Silent subtree loss in the scanner** — `FileScanner` called `enumerator.skipDescendants()`
  for every entry matching an exclude pattern, *files included*. `skipDescendants()` skips the
  subdirectory the enumerator is about to descend into, so an excluded file sitting immediately
  before a real directory swallowed that entire subtree. Nothing failed and nothing was logged:
  the files were simply absent from every snapshot. A single stray `.DS_Store` was enough — on
  this machine it cost `FDE_Update/zzArchive/` (6 files) and
  `the-standing-egg/docs/archive/exports/` (4 files), and any `*.log`, `*.tmp`, `*.pyc` or
  `*.jsonl` in the wrong position would do the same. `skipDescendants()` is now called only for
  directories.
- **Misleading advice on DLP failures** — these surfaced as `permission_denied`, whose
  suggested action is "check Full Disk Access". No local setting fixes a Purview policy, so
  the operator was sent chasing a fix that does not exist.
- **`files_skipped` never reported** — the field was written to `status.json` but never
  assigned, so it always read 0 while `errors.json` listed skipped files.
- **Stale recovery installer on the backup disk** — `install.sh` synced the `.app` and then
  copied "the newest `.pkg` lying around", which nothing ever rebuilt. The artifact whose
  entire purpose is restoring the app from the backup had sat at 1.0.0 since March while the
  installed app moved on: the one scenario it exists for would have handed back a five-month-old
  build. `install.sh` now builds the installer it ships (`build-pkg.sh`, which produces the app
  once and both artifacts from it), pins the copy to the version it just built rather than to a
  glob, and removes any older `.pkg` from the disk so there are never two with no way to tell
  which matches the `.app` beside them. `build-pkg.sh` also derives the version from `build.sh`
  instead of repeating the literal — the same drift, one level down.
- **Concurrency warnings in `AppDelegate`** — four `capture of 'self' with non-Sendable type`
  warnings. `AppDelegate` touches AppKit and `uiState` throughout, both main-thread-only, so the
  isolation was already real and simply undeclared; the class is now `@MainActor`. `runDiskutil`
  is explicitly `nonisolated`, since `handleEject` calls it from a background queue precisely
  because it blocks. Builds clean.

### Notes
- The DLP check runs **after** the hard-link attempt, not before. DLP vetoes the copy, not the
  link, so a file already present in the previous snapshot is still linked into the new one and
  stays in the backup chain. Enabling the guard never evicts what is already backed up.

## [2.2.0] - 2026-03-20

### Fixed
- **Lock file race condition** — lock format extended to `PID\nTIMESTAMP\nUUID`; stale cleanup only removes dirs older than 2 hours when no live owner is found (F-01)
- **Cancel safety** — cancelling a backup now deletes the in-progress snapshot instead of renaming it to a corrupt final snapshot (F-02)
- **Mount validation** — `statfs()` was returning success on stale `/Volumes/X` dirs even after disk ejection; now uses `mountedVolumeURLs()` to verify real mount (F-03)
- **Updater rollback** — auto-updater now verifies codesign + bundle ID before installing, rolls back automatically on rsync failure (F-04)
- **Undo restore** — restore now writes `manifest.json` with overwritten paths for precise undo; falls back to top-level scan for legacy dirs (F-05)
- **Traversal errors surfaced** — `FileScanner` now calls `onTraversalError` callback instead of silently swallowing directory read errors (F-08)
- **Status write errors** — critical status file writes no longer silently fail; errors are logged (F-09)
- **Free space preflight** — restore checks available disk space before starting (F-10)
- **LaunchAgent scheduler** — migrated from deprecated `launchctl load/unload` to `launchctl bootstrap/bootout` (F-11)
- **Version string** — CLI `--version` now reads from `Bundle` instead of a hardcoded "2.0.0" (F-12)
- **`~/` directory in repo** — accidental `~/` directory committed to repo root removed; added to `.gitignore` (F-13)
- **HardLinker mtime tolerance** — reduced from 1 second to 1 millisecond to avoid false cache hits on fast filesystems (F-07)
- **README false claim** — removed statement that COPYFILE_CLONE (APFS cloning) is used; it is explicitly forbidden as it performs a destructive move across volumes (F-23)

### Added
- **Transient UI states** — `.stopping` and `.restoring` app states prevent status flickering during stop/restore transitions (F-14)
- **Diagnostics error card** — when last backup failed, popover shows localised error title, suggested action, and "Show Log" / "Retry" buttons (F-15)
- **VoiceOver / Accessibility** — status dot, progress bar, badge, and all action buttons have `accessibilityLabel` / `accessibilityHint` (F-16)
- **Update banner dismiss** — × button lets user dismiss the update notification; banner shows download/verify/install phase text during update (F-17)
- **Post-restore result card** — shows restored/overwritten/failed counts for 60 seconds after a restore completes (F-18)
- **Cached backup state** — `hasBackups` and `canUndo` are cached in `AppUIState`; no disk I/O on each SwiftUI render cycle (F-19)
- **Phase-coloured progress bar** — scanning=grey, copying=gold, finalising=green, cancelled=red (F-21)
- **Animated menu-bar icon** — 3-frame pulse: gold=running, orange=stopping, blue=restoring (F-22)
- **Unified error taxonomy** — `ErrorReporter` provides `localizedTitle(for:)` and `suggestedAction(for:)` for all error categories (F-06)

### UI
- **Popover restructured** — 4 stable zones: Header / Health / Actions / Context; width 300 → 320 px (F-20)
- **Primary action button** — context-aware filled button: gold "Start Backup" at rest, red "Stop Backup" while running, inline label during stopping/restoring
- **Italian labels** — action buttons localised to Italian (Ripristina, Annulla, Espelli, Esci, Pianificazione)

## [2.1.0] - 2026-03-20

### Fixed
- **Snapshot path structure (CRITICAL)** -- `FileScanner` now uses the home directory as the base path for all sources. Previously each source path was used as its own base, causing all files to be stored flat in the snapshot root (e.g. `~/GitHub/MyRepo/file.swift` → `snapshot/file.swift`). Now stored as `snapshot/GitHub/MyRepo/file.swift`. This fix is required for cross-machine restore to work correctly.
- **Restore on different Mac** -- replaced `ConfigDiscovery.discover()` (filters by file existence) with new `ConfigDiscovery.candidatesForRestore(snapshotTopLevels:)` that matches against snapshot contents without requiring files to exist on the target machine.
- **Restore `~/` path bug** -- `confirmRestore()` now strips `~/` prefix before passing paths to `RestoreEngine` (was causing `snapshot/~/.gitconfig` lookups that always failed).
- **Restore UI categories** -- restore tree now shows the same categories as backup (Shell, Git, SSH, etc.) instead of flat "Dotfiles / Folders & Repos".
- **Repo restore** -- GitHub/Developer/Projects repos are scanned directly from snapshot subdirectories and shown individually in the "Repos" category.
- **Restore destination display** -- each restore item now shows destination path and `✚ nuovo` / `⚠ sovrascrive` badge.
- **Restore order** -- Homebrew packages are now installed *before* restoring config files (tools must exist before their config).
- **Restore progress** -- popover reopens automatically during restore to show live `[X/N] filename` progress bar.
- **StatusManager auto-create** -- if backup disk is mounted but the `RustyMacBackup/` folder was deleted, it is recreated automatically instead of showing NO DISK.
- **Stale lock detection** -- StatusManager verifies PID liveness with `kill(pid, 0)` to remove locks left by crashed processes.
- **"No backups yet"** -- synthesizes `lastCompleted` from snapshot folder names on disk when `status.json` is missing.
- **Tailscale** -- added to Cloud category in ConfigDiscovery (`~/Library/Preferences/io.tailscale.ipn.macos.plist` + `~/Library/Application Support/Tailscale`).

### Added
- **Add custom paths to backup** -- "＋ Aggiungi cartella o file…" button in backup tree opens NSOpenPanel; selected paths added to "Custom" category and saved to config.
- **Custom restore destination** -- each restore item has an ↗ button to redirect it to a different folder on the target machine (e.g. restore `~/Downloads` to `~/Documents/OldDownloads`).
- **Snapshot picker** -- when multiple snapshots exist, shows a picker with human-readable dates and "Ultimo" badge before opening the restore tree.
- **Schedule UI** -- "Schedule: Off/ogni 1h/…" button in popover wired to `launchd` via `ScheduleManager`; options: disable, hourly, every 6h, nightly at 00:00/02:00/03:00.
- **Parallel backup workers** -- `withThrowingTaskGroup` with 8 concurrent workers replaces sequential `for-await` loop (~2x throughput improvement).
- **Adaptive I/O throttle** -- `IOPOL_DEFAULT` on AC power, `IOPOL_THROTTLE` on battery; bird-safe pause 5ms on AC vs 100ms on battery.
- **`install.sh` syncs to backup disk** -- copies `.app` and latest `.pkg` to backup destination after every install.



### Fixed
- **BackupEngine crash (EXC_BAD_ACCESS)** -- replaced `UnsafeMutablePointer<Int64>` + `defer { deallocate() }` with a heap-allocated `Counters` class; ARC now guarantees pointer lifetime matches the `Task.detached` walker closure, eliminating the use-after-free race condition that caused crashes during actual backup runs.

## [2.0.0] - 2026-03-20

### SwiftUI UI Rewrite + Auto-Update

Complete UI rewrite from AppKit (flat NSStackView of 400+ items) to SwiftUI tree view. Added GitHub-based auto-update pipeline.

### Added
- **SwiftUI tree view** -- collapsible categories (Shell, Git, SSH, Terminal, Editor, AI Tools, Auth, Cloud, macOS, Repos) with tri-state checkboxes (checked / unchecked / mixed via native `NSButton` `allowsMixedState`)
- **AppUIState** -- shared `ObservableObject` bridging AppKit `AppDelegate` and SwiftUI views
- **Auto-updater** -- checks `api.github.com/repos/roberdan/RustyMacBackup/releases/latest` on launch, downloads `.app.zip`, installs in-place via `rsync` (preserves FDA permissions), relaunches
- **Update banner** -- blue banner in popover shows available version + spinner during download
- **GitHub Release workflow** -- `.github/workflows/release.yml` produces `.pkg` + `.app.zip` artifacts on tag push
- **`install.sh`** -- in-place installer: `rsync Contents/` preserves `.app` path so macOS TCC keeps FDA grant

### Changed
- `TreeWindowController` -- replaced ~365 lines of AppKit with thin `NSHostingController<TreeView>` wrapper
- `PopoverViewController` -- replaced ~310 lines of AppKit with thin `NSHostingController<PopoverView>` wrapper
- `AppDelegate` -- removed `PopoverDelegate`/`TreeWindowDelegate` conformances; uses closure callbacks + `AppUIState`
- `build.sh` -- `VERSION` from env var, stamps `Info.plist` in bundle, added `-framework SwiftUI`
- `build-pkg.sh` -- produces both `.pkg` AND `.app.zip`
- Version bumped to 2.0.0

### Removed
- `TreeWindowDelegate` and `PopoverDelegate` protocols -- replaced by closure callbacks



### Safe Whitelist-Only Rewrite

Complete safety overhaul: switched from dangerous blacklist model (backup everything, exclude bad stuff) to whitelist-only (backup ONLY chosen folders). The previous version caused system instability by scanning TCC-protected directories, triggering tccd crashes and bird mass-eviction cascades.

### Added
- **Whitelist-only backup model** -- `source.paths = [...]` replaces recursive home directory scanning
- **ConfigDiscovery** -- auto-detects installed dev tools (shells, editors, terminals, Git, SSH, AI tools, etc.)
- **Forbidden path enforcement** -- hardcoded blocklist of system/TCC-protected paths that can never be backed up
- **`discover` CLI command** -- shows all detected dev tool configs on your Mac
- **NSPopover UI** -- modern popover with vibrancy, replacing NSMenu-based UI
- **Add Folder via NSOpenPanel** -- file picker with forbidden path validation
- **Symlink skipping** -- FileScanner skips symbolic links to prevent loops and indirect TCC access
- **Single-file backup** -- can back up individual files (e.g. `~/.zshrc`) not just directories
- **Legacy config migration** -- old `source.path` + `extra_paths` format auto-migrates to `source.paths`
- **Config file permissions** -- saved with 0600 (owner-only read/write)
- **Restore path restriction** -- restore limited to home directory by default

### Removed
- **Full Disk Access requirement** -- no longer needed (whitelist model accesses only user-chosen paths)
- **FDACheck** -- removed TCC probing that could crash tccd
- **System path defaults** -- removed `/Applications`, `/opt/homebrew`, `/usr/local`, `/etc`, `/Library` from defaults
- **SpeedometerView** -- replaced by clean progress bar
- **MenuBuilder** -- replaced by PopoverViewController
- **Insecure auto-updater** -- removed (downloaded without signature verification)
- **Ferrari/Maranello Luce design** -- replaced by system-standard colors

### Fixed
- **System stability** -- no longer scans Library/Mail, Library/Messages, Library/Safari, Library/Containers, Library/CloudStorage, Library/Mobile Documents (TCC-protected paths)
- **iCloud daemon conflicts** -- no longer triggers bird mass-eviction by touching cloud-managed directories
- **StatusWriter race condition** -- atomic write replaces separate remove+move
- **ScheduleManager hardcoded path** -- now uses actual bundle executable path
- **CCC-aligned exclusions** -- added .Spotlight-V100, .fseventsd, DocumentRevisions-V100, .Trash, .TemporaryItems
- **App cache exclusions** -- added Caches, Cache, GPUCache, CachedData, CachedExtensions (VS Code/Cursor)

### Breaking Changes
- **Config format changed**: `source.path` + `extra_paths` replaced by `source.paths = [...]` (auto-migration supported)
- **No more Full Disk Access**: app no longer requests or needs FDA
- **CLI `config` subcommands**: `source`/`dest`/`exclude`/`include` replaced by `add`/`remove`
- **Version bumped to 2.0.0**

## [1.0.0] - 2026-03-19

### Full Swift Native Rewrite

Complete rewrite from Rust + Swift dual-binary to a single native Swift `.app` bundle.

### Added
- Single .app bundle serves as both menu bar app and CLI tool
- Backup engine with `copyfile()` APFS clone support and hard links
- Parallel file processing via Swift `TaskGroup` (8 workers)
- Manual TOML config parser (zero external dependencies)
- Battery-aware I/O throttling via `setiopolicy_np`
- Stale mountpoint detection via `statfs` device comparison
- 25 unit tests (ExcludeFilter, Retention, Config, BackupEngine, HardLinker)

## [0.3.1] - 2026-03-19

### Fixed
- Backup failures now diagnosed with actionable guidance
- Proactive disk diagnostics
- Eject disk visual feedback

## [0.3.0] - 2026-03-19

### Fixed
- Stale mountpoint detection
- Instant disk connect/disconnect detection

## [0.2.0] - 2026-03-18

### Added
- Auto-resume backup on disk reconnect
- Auto-updater checking GitHub releases

## [0.1.0] - 2026-03-17

### Added
- Initial release
