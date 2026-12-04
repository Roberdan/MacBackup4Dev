import Foundation

/// Space limit (4.6): the estimate from manifests, which snapshots may go, and a cleanup that
/// stops as soon as the backups are back under the limit.
final class SpaceBudgetTests {
    let safety = SafetyTests()
    private let gb = SpaceBudget.gigabyte

    func test_estimateFromWhatEachSnapshotAdded() throws {
        let now = Date()
        func ago(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }
        // Newest first; the oldest (30 days) is the full copy, then 10 GB a day for 14 days.
        var snapshots: [(timestamp: Date, copied: UInt64)] = (1...14).map { (ago(Double($0)), 10 * gb) }
        snapshots.append((ago(30), 400 * gb))
        let estimate = SpaceBudget.estimate(used: 600 * gb, snapshots: snapshots, now: now)
        try expectEqual(estimate.historyDays, 30, "history from the oldest snapshot")
        try expectEqual(estimate.baseline, 460 * gb, "used minus what the history added")
        try expectEqual(estimate.dailyGrowth, 10 * gb, "growth over the last 14 days")
        try expectEqual(estimate.days(fitting: 800 * gb), 34, "days that fit a limit")
        try expectEqual(estimate.days(fitting: 400 * gb), 0, "a limit under one full copy keeps nothing")
        try expectEqual(estimate.limit(keeping: 7), 530 * gb, "smallest limit for 7 days")
        try expectNil(SpaceBudget.estimate(used: 1, snapshots: [(now, 1)], now: now).days(fitting: gb), "no growth known yet")
    }

    func test_databaseCopiesCountAsAdded() throws {
        var manifest = SnapshotManifest(appVersion: "t", host: "h", startedAt: "", finishedAt: "", sources: [],
                                        missingSources: [], filesDiscovered: 1, filesProcessed: 1, filesCopied: 1,
                                        filesHardlinked: 0, filesSkipped: 0, bytesCopied: 100, errorCount: 0,
                                        traversalErrorCount: 0, git: [], databases: [], shrinkWarning: nil,
                                        complete: true, incompleteReasons: [])
        manifest.databases = [DatabaseRecord(kind: "postgres", source: "a", file: "x.dump", bytes: 1_000),
                              DatabaseRecord(kind: "sqlite", source: "b", file: nil, bytes: 50, error: "failed"),
                              DatabaseRecord(kind: "postgres", source: "c", file: "c.dump", bytes: 5_000, reused: true)]
        try expectEqual(SpaceBudget.added(by: manifest), 1_100, "files plus saved database copies, not failed or hard-linked ones")
    }

    func test_limitCleanupKeepsRecentDaysAndStopsUnderTheLimit() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box); CleanupJob.clear() }
        let dest = URL(fileURLWithPath: box.dest)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd_HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
        let now = Date()
        let names = [40, 30, 20, 10, 5, 3, 2, 1].map { f.string(from: now.addingTimeInterval(-Double($0) * 86_400)) }
        for name in names { try safety.makeSnapshot(dest, name, complete: true) }

        try expectEqual(SpaceBudget.candidates(at: dest, minDays: 7, now: now), Array(names.prefix(4)),
                        "only older than 7 days, oldest first")
        try expectEqual(SpaceBudget.candidates(at: dest, minDays: 1, now: now), Array(names.prefix(5)),
                        "the 3 newest complete are kept whatever the days")
        try expect(SpaceBudget.volumeSpaceUsed(dest.path) != nil, "the volume reports its used space")

        // Already under the target: the job stops before deleting anything.
        var plan = CleanupJob.plan(destination: dest, cutoff: now.addingTimeInterval(-7 * 86_400),
                                   names: SpaceBudget.candidates(at: dest, minDays: 7, now: now), now: now)
        plan.stopBelowBytes = UInt64.max
        CleanupJob.save(plan)
        let kept = try CleanupJob.run(plan, isCancelled: { false })
        try expect(kept.done.isEmpty, "nothing deleted under the limit")
        try expectEqual(SnapshotCatalog.list(at: dest).count, 8, "all snapshots still there")

        let realUsed = CleanupJob.usedSpace
        defer { CleanupJob.usedSpace = realUsed }
        final class Disk: @unchecked Sendable { var used: UInt64 = 0 }
        let disk = Disk()

        // Each deletion frees 10: from 100 to under the target 75 after three, the rest stays.
        disk.used = 100
        CleanupJob.usedSpace = { _ in disk.used }
        plan.stopBelowBytes = 75
        CleanupJob.save(plan)
        let cut = try CleanupJob.run(plan, isCancelled: { false }) { state in disk.used = 100 - 10 * UInt64(state.done.count) }
        try expectEqual(cut.done, Array(names.prefix(3)), "oldest first, stopped under the limit")
        try expect(SnapshotCatalog.list(at: dest).map(\.name).contains(names[3]), "the next old one is kept")
        CleanupJob.clear()

        // Deletions that free nothing: three in a row stop the job instead of emptying the history.
        let older = [70, 60, 50].map { f.string(from: now.addingTimeInterval(-Double($0) * 86_400)) }
        for name in older { try safety.makeSnapshot(dest, name, complete: true) }
        var stuck = CleanupJob.plan(destination: dest, cutoff: now.addingTimeInterval(-1 * 86_400),
                                    names: SpaceBudget.candidates(at: dest, minDays: 1, now: now), now: now)
        disk.used = 1_000
        stuck.stopBelowBytes = 10
        CleanupJob.save(stuck)
        let stopped = try CleanupJob.run(stuck, isCancelled: { false })
        try expectEqual(stopped.done, older, "three fruitless deletions, then it stops")
        try expectEqual(SpaceBudget.candidates(at: dest, minDays: 1, now: now).count, 2, "the other old ones are kept")
        try expect(Set(names.suffix(3)).isSubset(of: Set(SnapshotCatalog.list(at: dest).map(\.name))), "the newest complete ones are kept")
        CleanupJob.clear()

        // A cleanup the user chooses replaces one the limit started.
        var limitJob = plan; limitJob.pending = ["a", "b"]; limitJob.done = []; limitJob.stopBelowBytes = 5
        var chosen = plan; chosen.pending = ["c"]; chosen.stopBelowBytes = nil; chosen.fileCounts = ["c": 3]
        let merged = CleanupJob.merge(chosen, into: limitJob)
        try expectEqual(merged.pending, ["c"], "the user's choice")
        try expectNil(merged.stopBelowBytes, "and no stop rule")
    }

    /// On a plain (unencrypted) disk the used space includes other files: no limit plan.
    func test_limitOnlyForEncryptedBackups() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        var cfg = safety.config(box, sources: ["data"])
        cfg.retention.maxGB = 1
        try expect(!SpaceBudget.appliesTo(cfg), "plain disk: not available")
        try expectNil(SpaceBudget.overLimitPlan(config: cfg), "and never planned")
        cfg.encryption = EncryptionConfig(container: "/Volumes/D/MacBackup4Dev.sparsebundle", volume: "MacBackup4Dev-x")
        try expect(SpaceBudget.appliesTo(cfg), "encrypted store: available")
    }

    func test_configKeepsTheLimit() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        var cfg = safety.config(box, sources: ["data"])
        cfg.retention.maxGB = 1200
        cfg.retention.minDays = 10
        let url = box.root.appendingPathComponent("c.toml")
        try cfg.save(to: url)
        let back = try Config.load(from: url)
        try expectEqual(back.retention.maxGB, 1200, "limit saved")
        try expectEqual(back.retention.minDays, 10, "minimum days saved")
        try expectEqual(try Config.load(from: { () -> URL in
            let old = box.root.appendingPathComponent("old.toml")
            try? "[source]\npaths = []\n[destination]\npath = \"/tmp/x\"\n".write(to: old, atomically: true, encoding: .utf8)
            return old
        }()).retention.maxGB, 0, "older settings: no limit")
    }
}
