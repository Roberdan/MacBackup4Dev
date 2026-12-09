import Foundation
import CryptoKit

/// A consistent copy of one database, stored under `_rustymacbackup/databases/`.
/// Database files are excluded from the plain file copy (`*.db`, `*.sqlite`): copying a live
/// SQLite file can produce a corrupt copy, and Postgres keeps its data outside the home.
/// Scar 2026-10-06: VirtualBPM's history.db and the gbrain database were simply not in any
/// snapshot.
struct DatabaseRecord: Codable, Equatable {
    var kind: String          // "sqlite" | "postgres"
    var source: String        // ~/path for sqlite, database name for postgres
    var file: String?         // path inside the snapshot, relative to its root
    var bytes: UInt64
    var error: String?
    var databaseNames: [String]? = nil
    /// "gzip" when `file` is a gzip stream of the SQLite copy (4.7); absent for older snapshots.
    var compression: String? = nil
    /// Change detector of a plain PostgreSQL dump (4.7); a dump is reused only when it matches.
    var fingerprint: String? = nil
    /// True when `file` is a hard link to the previous snapshot's dump: it adds no space.
    var reused: Bool? = nil

    var savedDatabaseCount: Int { file == nil ? 0 : (databaseNames?.count ?? 1) }
}

struct DatabaseConfig: Equatable {
    var sqlite: [String] = []
    var postgres: [String] = []
    var postgresClusterIncremental = false
}

enum DatabaseDumps {
    static let directoryName = "databases"

    static var sqlite3: String? { Shell.find(["/usr/bin/sqlite3", "/opt/homebrew/bin/sqlite3"]) }

    /// pg_dump must not be older than the server: prefer the newest Homebrew keg.
    static var postgresBinDirectories: [String] {
        let fm = FileManager.default
        var candidates: [String] = []
        for root in ["/opt/homebrew/opt", "/usr/local/opt"] {
            let kegs = ((try? fm.contentsOfDirectory(atPath: root)) ?? [])
                .filter { $0.hasPrefix("postgresql@") }
                .sorted { (Int($0.dropFirst("postgresql@".count)) ?? 0) > (Int($1.dropFirst("postgresql@".count)) ?? 0) }
            candidates += kegs.map { "\(root)/\($0)/bin" }
        }
        candidates += ["/opt/homebrew/bin", "/usr/local/bin",
                       "/Applications/Postgres.app/Contents/Versions/latest/bin"]
        return candidates
    }

    static var pgDump: String? { Shell.find(postgresBinDirectories.map { $0 + "/pg_dump" }) }

    static func captureAll(config: DatabaseConfig, home: String, into snapshot: URL,
                           previousSnapshot: URL? = nil, now: Date = Date(),
                           postgresEnvironment: [String: String]? = nil,
                           cancelled: () -> Bool = { false },
                           onProgress: (_ index: Int, _ total: Int) -> Void = { _, _ in }) -> [DatabaseRecord] {
        let root = snapshot.appendingPathComponent(SnapshotManifest.directoryName)
            .appendingPathComponent(directoryName)
        var records: [DatabaseRecord] = []
        let sqlite = config.sqlite.filter { path in
            guard EngineInternalDatabases.isInternal(ConfigDiscovery.expand(path, home: home)) else { return true }
            Log.info("Skipped, a browser engine's own database: \(path)")
            return false
        }
        let total = sqlite.count + (config.postgresClusterIncremental ? 1 : config.postgres.count)
        for path in sqlite {
            onProgress(records.count + 1, total)
            records.append(captureSQLite(path: path, home: home, root: root, snapshot: snapshot))
        }
        if config.postgresClusterIncremental {
            onProgress(records.count + 1, total)
            do {
                records.append(try PostgresBackup.capture(databases: config.postgres, into: snapshot,
                                                          previousSnapshot: previousSnapshot, now: now,
                                                          environment: postgresEnvironment, cancelled: cancelled))
            } catch {
                records.append(DatabaseRecord(kind: PostgresBackup.kind, source: "PostgreSQL (cluster)",
                                              file: nil, bytes: 0, error: error.localizedDescription))
            }
        } else {
            for name in config.postgres {
                onProgress(records.count + 1, total)
                records.append(capturePostgres(database: name, root: root, snapshot: snapshot,
                                               previousSnapshot: previousSnapshot,
                                               environment: postgresEnvironment))
            }
        }
        return records
    }

    static func captureSQLite(path: String, home: String, root: URL, snapshot: URL) -> DatabaseRecord {
        let expanded = ConfigDiscovery.expand(path, home: home)
        var record = DatabaseRecord(kind: "sqlite", source: path, file: nil, bytes: 0)
        guard FileManager.default.fileExists(atPath: expanded) else {
            // A database that does not exist yet is not a failure (the app creates it later).
            record.error = nil
            return record
        }
        guard let sqlite3 else { record.error = "sqlite3 non trovato"; return record }
        let rel = expanded.hasPrefix(home + "/") ? String(expanded.dropFirst(home.count + 1))
                                                  : URL(fileURLWithPath: expanded).lastPathComponent
        let target = root.appendingPathComponent("sqlite").appendingPathComponent(rel)
        do {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        } catch {
            record.error = error.localizedDescription
            return record
        }
        // A database iCloud kept only in the cloud reads as "disk I/O error" (2026-12-09): bring it
        // and its side files back to the Mac first.
        for side in ["", "-wal", "-shm", "-journal"] where CoverageAuditor.isCloudOnly(expanded + side) {
            _ = GitSafety.download(expanded + side)
        }
        // `.backup` uses SQLite's online backup API: consistent even while the app writes.
        let escaped = target.path.replacingOccurrences(of: "'", with: "''")
        // No -readonly: a WAL database opened read-only cannot create its -shm file and fails
        // with "unable to open database file". `.backup` only reads the source anyway.
        let result = Shell.run(sqlite3, [expanded, ".timeout 10000", ".backup '\(escaped)'"],
                               timeout: 600)
        if result.ok, fileSize(target) != nil {
            // gzip -n (no name/time) replaces the copy by `<name>.gz`; restore reverses it with gunzip.
            let packed = Shell.run("/usr/bin/gzip", ["-n", "-6", "-f", target.path], timeout: 1800)
            let gz = URL(fileURLWithPath: target.path + ".gz")
            if packed.ok, let size = fileSize(gz) {
                record.file = relative(gz, to: snapshot)
                record.bytes = size
                record.compression = compressionGzip
            } else {
                try? FileManager.default.removeItem(at: gz)
                if let size = fileSize(target) {
                    // Compression failed: keep the plain copy rather than lose the database.
                    record.file = relative(target, to: snapshot)
                    record.bytes = size
                } else {
                    record.error = "compressione non riuscita"
                }
            }
        } else {
            record.error = String(result.stderr.prefix(300)).trimmingCharacters(in: .whitespacesAndNewlines)
            if record.error?.isEmpty ?? true { record.error = "copia non riuscita" }
        }
        return record
    }

    static let compressionGzip = "gzip"

    /// Writes a saved SQLite copy (plain, from before 4.7, or `.gz`) to `destination`, beside it
    /// first and renamed into place. Never overwrites an existing file.
    static func restoreSQLite(saved: URL, to destination: URL) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else {
            throw NSError(domain: "DatabaseDumps", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Il file esiste già: \(destination.path)"])
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staged = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).ripristino-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staged) }
        if saved.pathExtension == "gz" {
            guard fm.createFile(atPath: staged.path, contents: nil) else {
                throw NSError(domain: "DatabaseDumps", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Impossibile creare \(staged.path)"])
            }
            let out = try FileHandle(forWritingTo: staged)
            defer { try? out.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
            process.arguments = ["-dc", saved.path]
            process.standardOutput = out
            let errors = Pipe()
            process.standardError = errors
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw NSError(domain: "DatabaseDumps", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "Copia compressa non leggibile: \(saved.lastPathComponent)"])
            }
        } else {
            try fm.copyItem(at: saved, to: staged)   // plain copy, no clone flag
        }
        try fm.moveItem(at: staged, to: destination)
    }

    /// Change detector for one database, taken BEFORE the dump so that a write racing the dump
    /// can only make the next fingerprint differ (a redundant dump), never hide a change.
    /// Combines: server version, `pg_stat_database` row (stats_reset, rows inserted/updated/
    /// deleted: a crash that resets the statistics changes it), a hash of every relation's
    /// `relfilenode` (TRUNCATE/rewrite), every sequence's last value, and a hash of the
    /// schema-only dump (DDL, functions, views, grants), and the server's WAL position: it
    /// advances on every committed write of the cluster, so it covers counters that lag (they
    /// are flushed up to seconds late). It is cluster-wide, so a write to another database
    /// also forces a fresh dump (conservative). With `track_counts` off the counters stay at 0
    /// and the fingerprint would never change: nil. A standby has no current WAL position
    /// (the query fails): nil too. Any failure returns nil: no reuse.
    static func postgresFingerprint(database: String, environment: [String: String]?) -> String? {
        guard let psql = Shell.find(postgresBinDirectories.map { $0 + "/psql" }), let pgDump else { return nil }
        let sql = """
        select case when current_setting('track_counts') = 'on' then concat_ws('|', version(), pg_current_wal_lsn(),
          (select concat_ws(',', stats_reset, tup_inserted, tup_updated, tup_deleted) from pg_stat_database where datname = current_database()),
          (select md5(string_agg(oid || ':' || relfilenode, ',' order by oid)) from pg_class),
          (select md5(coalesce(string_agg(schemaname || '.' || sequencename || ':' || coalesce(last_value::text, ''), ',' order by schemaname, sequencename), '')) from pg_sequences)) end
        """
        let state = Shell.run(psql, ["--no-password", "-X", "-At", "-d", database, "-c", sql], timeout: 120,
                              environment: environment, inheritEnvironment: environment == nil)
        let schema = Shell.run(pgDump, ["--no-password", "-s", "-d", database], timeout: 300,
                               environment: environment, inheritEnvironment: environment == nil)
        let stateText = state.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard state.ok, schema.ok, !stateText.isEmpty else { return nil }
        // Recent pg_dump versions put a random `\restrict <key>` / `\unrestrict <key>` line in every dump.
        let stable = schema.stdout.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.hasPrefix("\\restrict ") && !$0.hasPrefix("\\unrestrict ") }.joined(separator: "\n")
        let digest = SHA256.hash(data: Data((stateText + "\n" + stable).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Hard-links the previous complete snapshot's dump when its fingerprint equals `fingerprint`.
    private static func reuseDump(database: String, fingerprint: String?, previousSnapshot: URL?,
                                  target: URL, snapshot: URL) -> DatabaseRecord? {
        guard let fingerprint, let previousSnapshot,
              let manifest = SnapshotManifest.read(from: previousSnapshot), manifest.complete,
              let old = manifest.databases.first(where: { $0.kind == "postgres" && $0.source == database
                  && $0.error == nil && $0.fingerprint == fingerprint }),
              let rel = old.file, !rel.hasPrefix("/"), !rel.split(separator: "/").contains(".."),
              let size = fileSize(previousSnapshot.appendingPathComponent(rel)), size > 0 else { return nil }
        let source = previousSnapshot.appendingPathComponent(rel)
        var info = stat()
        guard lstat(source.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        do {
            try FileManager.default.linkItem(at: source, to: target)
        } catch { return nil }
        var record = DatabaseRecord(kind: "postgres", source: database, file: nil, bytes: size)
        record.file = relative(target, to: snapshot)
        record.fingerprint = fingerprint
        record.reused = true
        return record
    }

    static func capturePostgres(database: String, root: URL, snapshot: URL,
                                previousSnapshot: URL? = nil,
                                environment: [String: String]? = nil) -> DatabaseRecord {
        var record = DatabaseRecord(kind: "postgres", source: database, file: nil, bytes: 0)
        guard let pgDump else { record.error = "pg_dump non trovato"; return record }
        let target = root.appendingPathComponent("postgres").appendingPathComponent("\(database).dump")
        do {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        } catch {
            record.error = error.localizedDescription
            return record
        }
        let fingerprint = postgresFingerprint(database: database, environment: environment)
        if let reused = reuseDump(database: database, fingerprint: fingerprint, previousSnapshot: previousSnapshot,
                                  target: target, snapshot: snapshot) {
            Log.info("PostgreSQL \(database) unchanged: previous dump reused")
            return reused
        }
        // Custom format: compressed, restorable table by table with pg_restore.
        let result = Shell.run(pgDump, ["-Fc", "--no-password", "-d", database, "-f", target.path],
                               timeout: 1800, environment: environment, inheritEnvironment: environment == nil)
        if result.ok, let size = fileSize(target) {
            record.file = relative(target, to: snapshot)
            record.bytes = size
            record.fingerprint = fingerprint
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        } else {
            record.error = String(result.stderr.prefix(300)).trimmingCharacters(in: .whitespacesAndNewlines)
            if record.error?.isEmpty ?? true { record.error = "dump non riuscito" }
        }
        return record
    }

    private static func fileSize(_ url: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? UInt64
    }

    private static func relative(_ url: URL, to base: URL) -> String {
        let b = base.standardizedFileURL.path + "/"
        let p = url.standardizedFileURL.path
        return p.hasPrefix(b) ? String(p.dropFirst(b.count)) : p
    }
}
