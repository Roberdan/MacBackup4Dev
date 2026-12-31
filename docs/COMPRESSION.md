# Compression of the backup copies

New copies in the encrypted store are compressed with the file system's own transparent
compression (decmpfs, what `ditto --hfsCompression` uses). macOS decompresses on every read, so
Finder, restore, `shasum` and older versions of this app see the original size, date and bytes.

## How a copy is compressed

1. The file is copied as always (`copyfile`, `COPYFILE_ALL`, never a clone flag).
2. `FileCompression` builds a compressed twin beside the copy, inside the running snapshot.
3. The twin is read back through macOS and compared byte by byte with the copy.
4. Attributes, ACL, owner, mode, flags and the exact dates are put on the twin.
5. The twin is renamed over the copy.

The source is never opened by this code. Anything that fails before step 5 removes the twin and
leaves the plain copy; `StoreCompression` logs and counts it (first 20 per run) and the snapshot
stays complete.

## Format

`com.apple.decmpfs` attribute with a 16-byte header (`fpmc`, type, original size) and 64 KB
chunks compressed with LZFSE:

- **type 11**: one chunk, data inside the attribute (3,802 bytes at most, header included);
- **type 12**: chunks in the resource fork after a table of 32-bit offsets.

A chunk that does not shrink is stored as `0xFF` plus its data. `ditto --hfsCompression` on
macOS 27 writes type 12 as well. LZFSE was chosen on the measurements below: smaller *and* faster than
zlib (types 3/4) at every useful level.

| Codec, 64 KB chunks, 315 MB of a developer's folder | Size left | Compress | Decompress |
|---|---|---|---|
| **LZFSE** | **24.7%** | **207 MB/s** | **2,744 MB/s** |
| LZVN | 28.6% | 141 MB/s | 2,472 MB/s |
| zlib 1 | 27.6% | 215 MB/s | 1,325 MB/s |
| zlib 5 | 25.7% | 122 MB/s | 1,426 MB/s |
| zlib 9 | 25.5% | 26 MB/s | 1,376 MB/s |

At background priority (how backups run) LZFSE compresses at 67 MB/s per worker on a 74 MB
sample. Measured 2026-12-31 on one Apple-silicon Mac with macOS 27.3; one run each, so read the
differences, not the decimals. Not tested on macOS 14 or 15.

## What is left plain

- Volumes without decmpfs (`VOL_CAP_FMT_DECMPFS_COMPRESSION`): ExFAT and most network shares.
- Files up to 8 KB. Lowering the limit to 4 KB made a 500 MB copy 1.5 points smaller and
  added 28% to the compression time.

  | Smallest file compressed (500 MB, 9,488 files, encrypted image) | Space used | Compression time |
  |---|---|---|
  | none compressed | 518 MB | - |
  | any size | 184 MB | 8.5 s |
  | over 4 KB | 184 MB | 6.4 s |
  | **over 8 KB** | **192 MB** | **5.0 s** |
  | over 16 KB | 202 MB | 4.2 s |

- Types already compressed (jpg, png, heic, mp4, mov, zip, gz, xz, dmg, docx…). PDF is tried: only 4
  could be measured (2 shrank), and one that does not shrink costs about 3 ms per MB.
- Files whose first 16 chunks (1 MB), or whose total, do not save 10%.
- Files over 2 GB, with other hard links, locked, already compressed, or with a resource fork.
- Database copies (already gzip or `pg_dump -Fc`), git bundles and PostgreSQL base backups: they do not
  go through the file copy.

Applications are compressed too. Signatures stay valid (tested with `SecStaticCodeCheckValidity`).

## What it gains

`measure-compression` on a real developer's folder, first 1.5 GB, 16,998 files:

| Size | Files | Compressed | Space left | Copy, ms/MB | Compress, ms/MB |
|---|---|---|---|---|---|
| < 8 KB | 12,346 | 0 | 100% | - | - |
| 8-16 KB | 1,861 | 1,409 | 49% | 44.1 | 47.6 |
| 16-64 KB | 2,144 | 1,809 | 34% | 19.1 | 24.9 |
| 64 KB-1 MB | 530 | 452 | 41% | 3.2 | 8.4 |
| > 1 MB | 117 | 45 | 71% | 0.8 | 2.6 |
| **All** | **16,998** | **3,715** | **68%** | **6.3** | **4.7** |

Half of this sample is Parquet, which does not shrink; the 500 MB sample above, without files over
20 MB, went down to 37%. Only new and changed files are compressed: existing snapshots stay as they are.

## Known cost: the order of the writes

Copying first and compressing afterwards writes the data twice. On an encrypted sparse image, 1.5 GB of
files (16,023, none over 20 MB):

| | Space used inside | Image size on the disk | Written to the image | Copy + compression |
|---|---|---|---|---|
| No compression | 1,537 MB | 1,557 MB | 2,131 MB | 12.7 s |
| **Copy, then compress (current)** | **1,104 MB** | **1,347 MB** | **2,561 MB** | **20.9 s** |
| Compress straight from the source (prototype) | 1,104 MB | 1,130 MB | 1,132 MB | 18.1 s |

The image grows more than its content because the space of the plain copies is freed only after it was
taken; later backups reuse it. On a NAS the current order therefore saves space, **not** traffic:
it writes 20% more. The prototype reads the source through a read-only descriptor and falls back to the
usual copy; it is not in the app. `perf` shows what the current order costs in real backups.

## Try it

```bash
MacBackup4Dev measure-compression ~/Projects --max-mb 500
MacBackup4Dev measure-compression ~/Projects --to /Volumes/SomeDisk
```

The folder is only read; copies go to a temporary folder and are deleted.
