import Foundation

private func unwrap<T>(_ value: T?, _ what: String) throws -> T {
    guard let value else { throw TestFailure.failed("missing \(what)") }
    return value
}

private func completeManifest(_ record: DatabaseRecord) throws -> SnapshotManifest {
    let base = #"{"formatVersion":1,"appVersion":"t","host":"h","startedAt":"","finishedAt":"","sources":[],"missingSources":[],"filesDiscovered":0,"filesProcessed":0,"filesCopied":0,"filesHardlinked":0,"filesSkipped":0,"bytesCopied":0,"errorCount":0,"traversalErrorCount":0,"git":[],"databases":[],"complete":true,"incompleteReasons":[]}"#
    var m = try JSONDecoder().decode(SnapshotManifest.self, from: Data(base.utf8))
    m.databases = [record]
    return m
}

/// 4.7: SQLite copies are gzip-compressed; an unchanged PostgreSQL dump is hard-linked.
final class DatabaseSavingTests {
    let safety = SafetyTests()

    private func sqlite(_ path: String, rows: Int) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        let sql = "create table t(v text); with recursive c(i) as (select 1 union all select i+1 from c where i<\(rows)) insert into t select hex(randomblob(4)) || 'padding-padding-padding' from c;"
        let r = Shell.run("/usr/bin/sqlite3", [path, sql])
        try expect(r.ok, "sqlite fixture: \(r.stderr)")
    }

    func test_sqliteCopiesAreCompressedAndRestorable() throws {
        let box = try safety.makeSandbox()
        defer { safety.cleanup(box) }
        let db = box.home + "/data/app.db"
        try sqlite(db, rows: 20000)
        let snapshot = box.root.appendingPathComponent("snap")
        let root = snapshot.appendingPathComponent("_rustymacbackup/databases")
        let record = DatabaseDumps.captureSQLite(path: "~/data/app.db", home: box.home, root: root, snapshot: snapshot)
        try expect(record.error == nil, "no error: \(record.error ?? "")")
        try expectEqual(record.compression, "gzip", "record says gzip")
        let file = try unwrap(record.file, "saved file")
        try expect(file.hasSuffix("data/app.db.gz"), "file is the .gz: \(file)")
        let plainSize = (try FileManager.default.attributesOfItem(atPath: db)[.size] as? UInt64) ?? 0
        try expect(record.bytes < plainSize, "smaller than the original (\(record.bytes) < \(plainSize))")
        try expect(!FileManager.default.fileExists(atPath: root.path + "/sqlite/data/app.db"), "no plain copy left")
        let restored = URL(fileURLWithPath: box.root.path + "/out/app.db")
        try DatabaseDumps.restoreSQLite(saved: snapshot.appendingPathComponent(file), to: restored)
        let count = Shell.run("/usr/bin/sqlite3", [restored.path, "select count(*) from t"])
        try expectEqual(count.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "20000", "restored rows")
        var refused = false
        do { try DatabaseDumps.restoreSQLite(saved: snapshot.appendingPathComponent(file), to: restored) } catch { refused = true }
        try expect(refused, "never overwrites")
        // A copy saved before 4.7 is plain and restores too.
        let old = box.root.appendingPathComponent("old.db")
        try FileManager.default.copyItem(atPath: db, toPath: old.path)
        let back = URL(fileURLWithPath: box.root.path + "/out/old-restored.db")
        try DatabaseDumps.restoreSQLite(saved: old, to: back)
        try expect(Shell.run("/usr/bin/sqlite3", [back.path, "select count(*) from t"]).stdout.contains("20000"), "plain copy restores")
        // The new-Mac restore step reads the compressed copy too.
        let target = box.home + "/restored-by-step.db"
        let step = NewMacRestore.restoreDatabase(DatabaseRecord(kind: "sqlite", source: target, file: file, bytes: record.bytes),
                                                  snapshot: snapshot, home: box.home, dryRun: false)
        try expect(!step.failed, "new-Mac step: \(step.text)")
        try expect(Shell.run("/usr/bin/sqlite3", [target, "select count(*) from t"]).stdout.contains("20000"), "step restored a database, not gzip bytes")
        let legacy = try JSONDecoder().decode(DatabaseRecord.self,
            from: Data(#"{"kind":"sqlite","source":"~/a.db","file":"a.db","bytes":3}"#.utf8))
        try expectNil(legacy.compression, "old manifest decodes")
    }
}

extension PostgresBackupTests {
    func test_unchangedDumpIsHardLinkedAndChangeIsDumpedAgain() throws {
        let cluster = try Cluster()
        defer { cleanup([cluster]) }
        let box = try SafetyTests().makeSandbox()
        defer { SafetyTests().cleanup(box) }
        try cluster.sql("CREATE DATABASE sample")
        try cluster.sql("CREATE TABLE items(id integer PRIMARY KEY); INSERT INTO items SELECT generate_series(1,100)", database: "sample")
        func snapshot(_ name: String) throws -> (URL, DatabaseRecord) {
            let snap = box.root.appendingPathComponent(name)
            let root = snap.appendingPathComponent("_rustymacbackup/databases")
            let previous = box.root.appendingPathComponent("prev")
            let r = DatabaseDumps.capturePostgres(database: "sample", root: root, snapshot: snap,
                                                  previousSnapshot: FileManager.default.fileExists(atPath: previous.path) ? previous : nil,
                                                  environment: cluster.environment)
            try expect(r.error == nil, "dump: \(r.error ?? "")")
            return (snap, r)
        }
        func publish(_ snap: URL, _ record: DatabaseRecord) throws {
            try completeManifest(record).write(to: snap)
            let previous = box.root.appendingPathComponent("prev")
            try? FileManager.default.removeItem(at: previous)
            try FileManager.default.moveItem(at: snap, to: previous)
        }
        let (s1, r1) = try snapshot("s1")
        try expect(r1.fingerprint != nil, "fingerprint stored")
        try publish(s1, r1)
        let prev = box.root.appendingPathComponent("prev")
        let firstInode = try inode(prev.appendingPathComponent(try unwrap(r1.file, "file")))
        let (s2, r2) = try snapshot("s2")
        try expectEqual(try inode(s2.appendingPathComponent(try unwrap(r2.file, "file"))), firstInode, "unchanged: same inode")
        try cluster.sql("INSERT INTO items VALUES (1000)", database: "sample")
        let (s3, r3) = try snapshot("s3")
        try expect(try inode(s3.appendingPathComponent(try unwrap(r3.file, "file"))) != firstInode, "data change: new dump")
        try publish(s3, r3)
        try cluster.sql("ALTER TABLE items ADD COLUMN note text", database: "sample")
        let (s4, r4) = try snapshot("s4")
        try expect(try inode(s4.appendingPathComponent(try unwrap(r4.file, "file"))) != (try inode(prev.appendingPathComponent(try unwrap(r3.file, "file")))), "schema change: new dump")
    }

    func test_noReuseWhenStatisticsAreOffOrCannotBeTrusted() throws {
        let cluster = try Cluster()
        defer { cleanup([cluster]) }
        let box = try SafetyTests().makeSandbox()
        defer { SafetyTests().cleanup(box) }
        try cluster.sql("CREATE DATABASE sample")
        try cluster.sql("ALTER DATABASE sample SET track_counts = off")
        try cluster.sql("CREATE TABLE items(id integer PRIMARY KEY); INSERT INTO items VALUES (1)", database: "sample")
        try expectNil(DatabaseDumps.postgresFingerprint(database: "sample", environment: cluster.environment),
                      "track_counts off: no fingerprint")
        let previous = box.root.appendingPathComponent("prev")
        func dump(_ name: String, previous: URL?) -> (URL, DatabaseRecord) {
            let snap = box.root.appendingPathComponent(name)
            let r = DatabaseDumps.capturePostgres(database: "sample", root: snap.appendingPathComponent("_rustymacbackup/databases"),
                                                  snapshot: snap, previousSnapshot: previous, environment: cluster.environment)
            return (snap, r)
        }
        let (s1, r1) = dump("s1", previous: nil)
        try completeManifest(r1).write(to: s1)
        try FileManager.default.moveItem(at: s1, to: previous)
        try cluster.sql("INSERT INTO items VALUES (2)", database: "sample")
        let (s2, r2) = dump("s2", previous: previous)
        try expect(r2.error == nil && r2.reused != true, "fresh dump, not reused: \(r2.error ?? "")")
        try expect(try inode(s2.appendingPathComponent(try unwrap(r2.file, "file")))
                   != (try inode(previous.appendingPathComponent(try unwrap(r1.file, "file")))), "new file after the insert")
        try cluster.sql("ALTER DATABASE sample RESET track_counts")
        try expect(DatabaseDumps.postgresFingerprint(database: "sample", environment: cluster.environment) != nil,
                   "with statistics on it has one again")
    }
}
