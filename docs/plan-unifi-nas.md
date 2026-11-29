# Plan: back up to the UniFi NAS (UNAS)

Status: Phase 2 built in 4.4.0 (2026-11-29) before the NAS arrived; Phase 0 measurements and
the first real move wait for the NAS. Phase 3 still open. Today's destination: encrypted sparsebundle
`MacBackup4Dev.sparsebundle` on the USB disk `RoberdanBCK` (1.0 TB used of 1.8 TB, 2.46 M
files per snapshot, ~110 snapshots of history).

## Starting point (verified in code)

- The design already fits a network disk. Hard links (our deduplication) cannot be created on
  an SMB share by macOS, but they work *inside* a sparsebundle stored on it: the same approach
  Time Machine uses for network destinations. `EncryptedStore` already stores everything in a
  sparsebundle, so the engine, retention, restore and new-Mac flows need no change.
- Nothing refuses a network volume: `OnboardingView` and `PopoverView` list every mounted
  volume, `createStore(on:)` accepts any folder, `isVolumeReallyMounted` sees `smbfs` mounts.
  A share mounted by hand in the Finder would probably work today; what is missing is the
  behaviour around it (mounting, absence, interruptions, speed).
- UNAS models (UNAS 2/4/Pro/Pro 4/Pro 8) all offer SMB and NFS; recent UniFi Drive also offers
  Time Machine, which is not an option on MDM-restricted Macs (the reason this app exists).

## Phase 0 — when the NAS arrives (half a day, manual, no code)

1. On UniFi Drive: a dedicated share (e.g. `MacBackup`) and a dedicated user with access only
   to it, SMB only (not NFS: no per-user authentication on macOS without Kerberos). No UniFi
   file encryption on that share: the store is already AES-encrypted with Roberto's password.
   Cap the share with a quota (e.g. 3 TB) so the image cannot fill the NAS.
2. Wired connection for the first copy if possible.
3. Measure on the real network, with a throwaway store on the share: write speed, time of a
   small backup, behaviour across sleep and a Wi-Fi drop. These numbers decide Phase 2 limits.

## Phase 1 — move the history, not just new backups (1–2 days)

- Copy the existing sparsebundle to the share as files (bands), then verify it opens
  (`hdiutil verify`, open + `snapshots`). This keeps all history and the hard links, which a
  file-by-file copy would expand to many TB. ~1 TB: about 1.5 h on 2.5 GbE, 4–6 h on Wi-Fi.
- Switch `encryption.container` to the share; keep the USB copy untouched until the NAS has
  made several complete backups (rollback = point the config back).
- Band size: images created by us use the 8 MB default, i.e. ~130 k band files for 1 TB on
  the share. Acceptable for SMB; new network stores are created with larger bands
  (`sparse-band-size`, e.g. 64 MB) only if Phase 0 measurements show a benefit.

## Phase 2 — make the network a first-class destination (4.4, ~1 week incl. tests)

1. **Remember the share** (`destination.network = "smb://user@unas.local/MacBackup"`), its
   password in the login Keychain via `/usr/bin/security` only (same rule as the store password).
2. **Mount on demand** before a backup (NetFS / `mount_smbfs`, password on stdin, never in
   arguments), open the store, back up, close the store, unmount the share. The menu's
   "Espelli" becomes "Scollega".
3. **Away from home is not an error.** If the NAS is unreachable the scheduled backup is
   skipped quietly ("NAS non raggiungibile, riprovo"), not logged as a failed backup every hour;
   the menu shows the last complete backup and how old it is. Warn only after N days without one.
4. **Interruptions.** Sleep, Wi-Fi changes or a NAS reboot mid-backup: the run is abandoned as
   today (`in-progress-*` removed next time), the image is detached with `-force` if the share
   vanished, and `checkAndRepair` (fsck) runs at the next open. Prevent idle sleep while a
   network backup writes (power assertion), and do not start on battery below a threshold.
5. **Sizing and free space** come from the share quota, not the NAS total; the large-drop and
   space-recovery logic stays as is. `hdiutil compact` over SMB is slow: run it only when idle
   and on power, never inside a scheduled job.
6. **Recovery copy** of the app goes to the share root as it does on the USB disk.
7. **Tests**: fake mount/unmount boundary (like `LoginItemTests`), unreachable NAS, share
   lost mid-run, wrong password, quota full. One opt-in real-share test, never in CI.

## Phase 3 — two destinations, 3-2-1 (optional, after 4.4)

The NAS as the hourly/daily destination and the USB disk as a second, offline copy refreshed
weekly (or kept off-site). Needs per-destination status, retention and "last complete" in the
menu. Decide after living with Phase 2 for a few weeks.

## Risks

- Sparsebundles on SMB can be damaged by a disconnect during write: mitigated by the fsck on
  open, the 3 newest complete snapshots kept by retention, and keeping the USB copy (Phase 3).
- First-copy and per-backup speed over Wi-Fi: measured in Phase 0 before switching.
- UniFi Drive updates changing SMB behaviour: the opt-in real-share test catches regressions.
