import Foundation

/// "Libera spazio" as a resumable job (4.5): parallel removal that can stop between two files,
/// a saved plan that goes on later, and the same protections as the preview.
final class CleanupJobTests {
    let safety = SafetyTests()
    private let fm = FileManager.default

    func test_parallelRemovalStopsAndResumesWithoutTouchingSharedFiles() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let keep = box.root.appendingPathComponent("keep")
        let doomed = box.root.appendingPathComponent("doomed")
        for d in 0..<20 {
            for f in 0..<100 {
                let original = keep.appendingPathComponent("d\(d)/f\(f)")
                try safety.write("data \(d)-\(f)", to: original.path)
                try fm.createDirectory(at: doomed.appendingPathComponent("d\(d)"), withIntermediateDirectories: true)
                try fm.linkItem(at: original, to: doomed.appendingPathComponent("d\(d)/f\(f)"))
            }
        }
        final class Seen: @unchecked Sendable { var removed: Int64 = 0; let lock = NSLock() }
        let seen = Seen()
        let finished = try SnapshotRemoval.remove(doomed, isCancelled: { seen.lock.withLock { seen.removed >= 500 } },
                                                  onRemoved: { n in seen.lock.withLock { seen.removed = max(seen.removed, n) } })
        try expect(!finished, "stopped when asked")
        try expect(fm.fileExists(atPath: doomed.path), "what is left stays for later")
        try expect(try SnapshotRemoval.remove(doomed, isCancelled: { false }), "resumed to the end")
        try expect(!fm.fileExists(atPath: doomed.path), "gone")
        var info = stat()
        try expect(lstat(keep.appendingPathComponent("d7/f42").path, &info) == 0 && info.st_nlink == 1, "shared file kept, one link left")
        try expectEqual(try String(contentsOf: keep.appendingPathComponent("d7/f42"), encoding: .utf8), "data 7-42", "its content untouched")
    }

    func test_jobPausesResumesAndKeepsProtectedSnapshots() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let dest = URL(fileURLWithPath: box.dest)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        let old = ["2026-10-01_000000", "2026-10-02_000000", "2026-10-03_000000"]
        let recent = ["2026-11-27_000000", "2026-11-28_000000", "2026-11-29_000000"]
        for name in old + recent { try safety.makeSnapshot(dest, name, complete: true) }
        for name in old { try safety.write("more", to: dest.appendingPathComponent(name + "/sub/g").path) }
        let cutoff = try unwrap(RetentionManager.parseBackupName("2026-11-20_000000"))
        let job = CleanupJob.plan(destination: dest, cutoff: cutoff, names: old + [recent[0]])
        try expectEqual(job.pending, old + [recent[0]], "oldest first")
        try expectEqual(job.totalFiles, 4, "file counts from the manifests")

        // Paused after the first snapshot: the plan is saved and the next one untouched.
        final class Flag: @unchecked Sendable { var stop = false }
        let flag = Flag()
        do {
            _ = try CleanupJob.run(job, isCancelled: { flag.stop }, progress: { state in if state.done.count >= 1 { flag.stop = true } })
            try fail("a paused job must say so")
        } catch CleanupJob.Stop.interrupted {}
        let saved = try unwrap(CleanupJob.load())
        try expectEqual(saved.done, [old[0]], "first one removed")
        try expect(!fm.fileExists(atPath: dest.appendingPathComponent(old[0]).path), "really gone")
        try expect(fm.fileExists(atPath: dest.appendingPathComponent(old[1]).path), "the rest waits")

        let final = try CleanupJob.run(saved, isCancelled: { false })
        try expectEqual(final.done, old, "every old one removed, in order")
        try expectEqual(SnapshotCatalog.list(at: dest).map(\.name), recent.reversed(), "the 3 newest complete ones are kept even if chosen")
        try expect(!((try? fm.contentsOfDirectory(atPath: dest.path)) ?? []).contains { $0.hasPrefix(".deleting-") }, "nothing half-removed left")
        CleanupJob.clear()
        try expectNil(CleanupJob.load(), "plan cleared")

        // The disk away: the job waits instead of failing.
        let gone = CleanupJob.State(destination: box.root.appendingPathComponent("unplugged").path, cutoff: cutoff,
                                    pending: ["x"], totalFiles: 0, startedAt: Date(), freeAtStart: 0)
        do { _ = try CleanupJob.run(gone, isCancelled: { false }); try fail("no disk, no run") }
        catch CleanupJob.Stop.diskAbsent {}
    }

    /// The menu's "Pausa" and "Annulla il resto" act on the saved plan while the job runs:
    /// the job must obey them, never overwrite them (review 4.5).
    func test_menuControlsWinOverTheRunningJob() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let dest = URL(fileURLWithPath: box.dest)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        let old = ["2026-10-01_000000", "2026-10-02_000000", "2026-10-03_000000", "2026-10-04_000000"]
        let recent = ["2026-11-27_000000", "2026-11-28_000000", "2026-11-29_000000"]
        for name in old + recent { try safety.makeSnapshot(dest, name, complete: true) }
        let cutoff = try unwrap(RetentionManager.parseBackupName("2026-11-20_000000"))
        defer { CleanupJob.clear() }

        // "Pausa" saved while the job runs: it stops and the saved plan stays paused.
        CleanupJob.save(CleanupJob.plan(destination: dest, cutoff: cutoff, names: old))
        do {
            _ = try CleanupJob.run(try unwrap(CleanupJob.load()), isCancelled: { false }) { state in
                guard state.done.count == 1, var saved = CleanupJob.load(), !saved.pausedByUser else { return }
                saved.pausedByUser = true
                CleanupJob.save(saved)
            }
            try fail("a pause from the menu must stop the job")
        } catch CleanupJob.Stop.interrupted {}
        try expect(try unwrap(CleanupJob.load()).pausedByUser, "still paused after the job saved its progress")
        try expect(fm.fileExists(atPath: dest.appendingPathComponent(old[1]).path), "nothing more removed")

        // "Annulla il resto": the job finishes and keeps the others.
        var resumed = try unwrap(CleanupJob.load())
        resumed.pausedByUser = false
        CleanupJob.save(resumed)
        let final = try CleanupJob.run(resumed, isCancelled: { false }) { state in
            guard state.done.count == 2, var saved = CleanupJob.load(), !saved.pending.isEmpty else { return }
            saved.pending = []
            CleanupJob.save(saved)
        }
        try expectEqual(final.done, Array(old.prefix(2)), "only what was already decided")
        try expect(fm.fileExists(atPath: dest.appendingPathComponent(old[2]).path)
                   && fm.fileExists(atPath: dest.appendingPathComponent(old[3]).path), "the rest is kept")
        try expect(CleanupJob.finish(), "nothing left: plan cleared")
    }

    func test_newPlanJoinsTheSavedOne() throws {
        let cutoff = Date()
        var earlier = CleanupJob.State(destination: "/Volumes/X/MacBackup4Dev", cutoff: cutoff.addingTimeInterval(-86_400),
                                       pending: ["b", "c"], totalFiles: 20, startedAt: Date(), freeAtStart: 5)
        earlier.done = ["a"]; earlier.removedFiles = 10; earlier.pausedByUser = true
        let new = CleanupJob.State(destination: earlier.destination, cutoff: cutoff, pending: ["a", "c", "d"],
                                   totalFiles: 30, startedAt: Date(), freeAtStart: 9)
        var counted = new
        counted.fileCounts = ["a": 10, "c": 10, "d": 10]
        try expectEqual(CleanupJob.merge(counted, into: earlier).totalFiles, 30, "only the new snapshot's files are added")
        let merged = CleanupJob.merge(new, into: earlier)
        try expectEqual(merged.pending, ["b", "c", "d"], "no duplicates, nothing removed twice")
        try expectEqual(merged.removedFiles, 10, "progress kept")
        try expectEqual(merged.freeAtStart, 5, "space freed counted from the first start")
        try expect(!merged.pausedByUser, "a new request resumes it")
        let other = CleanupJob.State(destination: "/Volumes/Y/MacBackup4Dev", cutoff: cutoff, pending: ["z"],
                                     totalFiles: 1, startedAt: Date(), freeAtStart: 0)
        try expectEqual(CleanupJob.merge(other, into: earlier), other, "another disk's plan replaces it")
    }

    private func unwrap<T>(_ value: T?) throws -> T {
        guard let value else { throw TestFailure.failed("missing value") }
        return value
    }
}
