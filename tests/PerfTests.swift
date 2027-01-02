import Foundation

/// How long each phase of a backup takes, in the manifest, the status and the `perf` table.
struct PerfTests {
    let safety = SafetyTests()

    private func prepareAndRun(_ config: Config, _ box: SafetyTests.Sandbox) throws -> BackupRunResult {
        let url = box.root.appendingPathComponent("config.toml")
        try config.save(to: url)
        let options = BackupRunOptions(home: box.home, captureEnvironment: false, captureGit: true,
                                       captureDatabases: true, auditCoverage: true, captureApplications: false)
        let outcome = ResultBox<Result<BackupRunResult?, Error>>()
        let done = DispatchSemaphore(value: 0)
        Task {
            do { outcome.value = .success(try await AutomaticCoverage.prepareAndRun(
                from: url, statusWriter: StatusWriter(directory: box.state), options: options)) }
            catch { outcome.value = .failure(error) }
            done.signal()
        }
        done.wait()
        guard let result = try outcome.value!.get() else { throw TestFailure.failed("backup cancelled") }
        return result
    }

    func test_everyPhaseIsRecordedInManifestStatusAndLog() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        try safety.write("one", to: box.home + "/data/a.txt")
        var config = safety.config(box, sources: ["data"])
        config.coverage.autoInclude = false
        let result = try prepareAndRun(config, box)
        guard let timings = SnapshotManifest.read(from: result.snapshot)?.timings else { throw TestFailure.failed("no timings in the manifest") }
        for phase in [BackupPhase.prepare, .storeOpen, .checks, .scan, .copy, .git, .coverage, .databases, .finalize, .worktrees] {
            try expect((timings[phase] ?? -1) >= 0, "\(phase.rawValue) is recorded")
        }
        try expectNil(timings[.nasMount], "a phase that did not run is absent")
        let sequential = BackupPhase.allCases.filter { $0 != .scan }.compactMap { timings[$0] }.reduce(0, +)
        try expect(sequential <= timings.totalSeconds + 0.001 && sequential > timings.totalSeconds * 0.8,
                   "the phases explain the total: \(sequential) of \(timings.totalSeconds)")
        try expectEqual(timings.destination, "disk", "destination kind")
        try expectEqual(StatusWriter(directory: box.state).read()?.timings, timings, "same in status.json")
        let log = try String(contentsOf: Log.logURL, encoding: .utf8)
        try expect(log.contains("Phase prepare:") && log.contains("Phase copy:") && log.contains("1 files"), "one line per phase in the log")
    }

    /// The store is closed after its manifest is written: the status keeps the time, the next snapshot records it.
    func test_nasConnectionAndClosingAreMeasured() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        try safety.write("one", to: box.home + "/data/a.txt")
        let disk = box.root.appendingPathComponent("disk")
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        let store = EncryptedStore.Setup(container: disk.appendingPathComponent(EncryptedStore.imageName).path,
                                         volume: "MB4DTest-\(UUID().uuidString.prefix(6).lowercased())")
        let original = NAS.boundary
        defer { NAS.boundary = original; NAS.clearMountedByApp(); EncryptedStore.close(store, force: true) }
        final class Mounts { var list: [(share: NetworkShare, mountPoint: URL)] = [] }
        let mounts = Mounts()
        NAS.boundary = NASBoundary(mounted: { mounts.list }, reachable: { _, _ in true },
                                   mountSilently: { share, _ in mounts.list = [(share, disk)]; return disk },
                                   mountWithLogin: { _, _ in throw NAS.Failure.loginCancelled("test") },
                                   unmount: { _ in mounts.list = []; return true })
        try EncryptedStore.create(store, password: "una frase lunga", sizeBytes: 5 * 1_073_741_824)
        var config = safety.config(box, sources: ["data"])
        config.coverage.autoInclude = false
        config.destination.path = store.destination
        config.encryption = EncryptionConfig(container: store.container, volume: store.volume, share: "smb://user@nas.example/Backup")
        func backUp() throws -> BackupRunResult {
            try EncryptedStore.open(store, password: "una frase lunga")
            try FileManager.default.createDirectory(atPath: store.destination, withIntermediateDirectories: true)
            return try prepareAndRun(config, box)
        }
        let first = try backUp()
        try expect(!EncryptedStore.isOpen(store), "closed after the backup")
        try expectEqual(first.manifest.timings?.destination, "nas", "destination kind")
        try expectNotNil(first.manifest.timings?[.nasMount], "connection time")
        let status = StatusWriter(directory: box.state).read()
        try expectEqual(status?.storeClose?.snapshot, first.snapshot.lastPathComponent, "closing time kept for the next snapshot")
        try expect((status?.timings?[.storeClose] ?? 0) > 0, "and shown with the last backup")
        let second = try backUp()
        try expectEqual(second.manifest.timings?.previousStoreClose, status?.storeClose, "recorded by the next one")
    }

    func test_perfTableReadsOldAndNewManifests() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let dest = URL(fileURLWithPath: box.dest)
        for name in ["2026-01-01_100000", "2026-01-02_100000", "2026-01-03_100000", "2026-01-04_100000"] {
            try safety.makeSnapshot(dest, name, complete: name != "2026-01-04_100000")
        }
        let measured = dest.appendingPathComponent("2026-01-03_100000")
        var manifest = SnapshotManifest.read(from: measured)!
        manifest.filesCopied = 7
        manifest.bytesCopied = 100 * 1_048_576
        manifest.timings = PhaseTimings(seconds: ["copy": 20, "git": 3.25], totalSeconds: 31, destination: "nas", copyWorkerSeconds: 80,
                                        previousStoreClose: PhaseTimings.StoreClose(snapshot: "2026-01-02_100000", seconds: 4.5))
        manifest.compression = StoreCompression.Summary(files: 5, logicalBytes: 90, plainBytes: 3 * 1_048_576, storedBytes: 1_048_576, seconds: 20)
        try manifest.write(to: measured)
        // A manifest written before the measurement has none of the new keys.
        let old = dest.appendingPathComponent("2026-01-02_100000")
        let raw = try String(contentsOf: SnapshotManifest.url(in: old), encoding: .utf8)
        try expect(!raw.contains("timings") && !raw.contains("ompression"), "fixture is an old manifest")

        let lines = PerfReport.lines(snapshots: SnapshotCatalog.list(at: dest), last: 2,
                                     storeClose: PhaseTimings.StoreClose(snapshot: "2026-01-03_100000", seconds: 6.5))
        func cells(_ line: String) -> [String] { line.components(separatedBy: "  ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
        let head = cells(lines[0]), new = cells(lines[1]), before = cells(lines[2])
        func value(_ row: [String], _ column: String) -> String { row[head.firstIndex(of: column)!] }
        try expectEqual(new.count, head.count, "every column is filled")
        try expectEqual(before.count, head.count, "also for an old manifest")
        try expectEqual([new[0], before[0]], ["2026-01-03_100000", "2026-01-02_100000"], "newest complete first, two rows")
        try expectEqual(["dest", "copiati", "MB/s", "compr", "risparmio", "copia", "git", "smonta", "totale"].map { value(new, $0) },
                        ["NAS", "7", "5.0", "25%", "2.0 MB", "20", "3.2", "6.5", "31"], "measured row")
        try expectEqual(["dest", "MB/s", "compr", "copia", "smonta"].map { value(before, $0) }, ["-", "-", "-", "-", "4.5"], "unmeasured row")
        try expect(!lines.contains { $0.contains("2026-01-01") }, "--last limits the rows")
        try expectEqual(PerfReport.lines(snapshots: [], last: 5).count, 1, "no backups: one sentence")
        try expectEqual(PerfReport.rows(from: ["--last", "3"]), 3, "--last N")
        try expectNil(PerfReport.rows(from: ["--last", "zero"]), "a bad number is refused")
    }
}
