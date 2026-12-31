# Compression of the backup copies

New copies in the encrypted store are compressed with the file system's own transparent
compression (decmpfs, what `ditto --hfsCompression` uses). macOS decompresses on every read, so
Finder, restore, `shasum` and older versions of this app see the original size, date and bytes.

## How a copy is compressed

1. `FileCompression.copy` opens the source read-only (`O_RDONLY | O_NOFOLLOW`) and compresses it
   chunk by chunk, computing the SHA-256 of what it reads.
2. The compressed file is built under a temporary name inside the running snapshot, created only once the
   first chunks prove worth it.
3. It is read back through macOS: size and SHA-256 must be those of what was read from the source.
4. Extended attributes, owner, mode, flags and the exact dates are put on it, as `copyfile` with
   `COPYFILE_ALL` leaves them (a test compares the two field by field).
5. If size, modification or change time of the source moved meanwhile, the file is thrown away.
6. It is renamed to its final name, never over an existing file. The ACL comes last: one that denies
   deletion would block the rename.

The source is never written. Whatever is not worth compressing, fails or changes meanwhile leaves nothing
behind and gets the usual copy (`copyfile`, `COPYFILE_ALL`, never a clone flag). `StoreCompression` logs
and counts failures (first 20 per run) and the snapshot stays complete. Unchanged files are hard-linked
before any of this; files only in the cloud (`SF_DATALESS`) are never opened here.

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
  added 28% to the compression time (measured with the earlier copy-then-compress order).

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
- Files over 2 GB, locked, or with a resource fork. Sources already compressed: `copyfile` keeps their
  compression.
- Database copies (already gzip or `pg_dump -Fc`), git bundles and PostgreSQL base backups: they do not
  go through the file copy.

Applications are compressed too. Signatures stay valid (tested with `SecStaticCodeCheckValidity`).

## What it gains

`measure-compression` on a real project folder, 570 MB, 5,054 files (second of two runs):

| Size | Files | Compressed | Space left | Usual copy, ms/MB | Compressed copy, ms/MB |
|---|---|---|---|---|---|
| < 4 KB | 1,614 | 0 | 100% | 251.8 | - |
| 4-8 KB | 1,190 | 0 | 100% | 78.9 | - |
| 8-16 KB | 987 | 844 | 54% | 35.0 | 46.3 |
| 16-64 KB | 957 | 708 | 58% | 13.9 | 21.5 |
| 64 KB-1 MB | 261 | 62 | 84% | 2.3 | 4.4 |
| > 1 MB | 45 | 34 | 27% | 0.3 | 4.4 |
| **All** | **5,054** | **1,648** | **36%** | **4.0** | **6.0** |

The last column is the whole compressed copy, reading and writing included, or the attempt on a file then
left plain; it replaces the usual copy, it is not added to it. The gain depends on the files: another
sample, half Parquet, only went down to 68%. Only new and changed files are compressed: existing
snapshots stay as they are.

## The order of the writes

The first version copied each file and compressed the copy afterwards, so the data was written twice.
Same 1,573 MB (25,791 files from project folders, none over 20 MB, 5,485 compressed), 4 workers, a new
AES-256 sparse image each time, three runs per row in rotating order. Bytes are those counted by the image's
own block device; medians:

| | Space used inside | Image size on the disk | Written to the image | Read from the image | Time |
|---|---|---|---|---|---|
| No compression | 1,652 MB | 1,675 MB | 1,654 MB | 178 MB | 4.5 s |
| Copy, then compress (before) | 371 MB | 1,442 MB | 1,837 MB | 1,531 MB | 8.7 s |
| **Compress straight from the source (current)** | **370 MB** | **403 MB** | **379 MB** | **58 MB** | **5.6 s** |

On this sample the current order writes 4.8 times less than the earlier one and 4.4 times less than no
compression; an earlier, less compressible sample gave 2.3 and 1.9 times. On a NAS the image is on the
network, so what is written to it is what has to travel. Measured on a local disk with the source already in
memory, 2026-12-31: a run over a real network share has not been timed. `perf` shows real backups.

## Try it

```bash
MacBackup4Dev measure-compression ~/Projects --max-mb 500
MacBackup4Dev measure-compression ~/Projects --to /Volumes/SomeDisk
```

The folder is only read; copies go to a temporary folder and are deleted.
