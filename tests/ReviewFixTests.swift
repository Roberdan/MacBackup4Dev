import Foundation

/// One test per finding of the 2026-10-06 pre-release review (H1–H4, M4, M5, M8, shrink).
final class ReviewFixTests {
    let safety = SafetyTests()

    /// H1: a file edited after a restore must survive "undo".
    func test_undoKeepsFilesChangedAfterRestore() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let snap = URL(fileURLWithPath: box.dest).appendingPathComponent("2026-10-05_000000")
        try safety.write("from backup", to: snap.path + "/cfg/new.txt")
        try safety.write("old", to: snap.path + "/cfg/rep.txt")
        try safety.write("local", to: box.home + "/cfg/rep.txt")
        let plan = SelectiveRestore.plan(snapshot: snap, paths: ["cfg"], destinationRoot: box.home)
        let (_, undoDir) = try SelectiveRestore.apply(plan, undoRoot: box.root.appendingPathComponent("undo"))
        // A week of work later…
        try "edited after restore, longer".write(toFile: box.home + "/cfg/new.txt", atomically: true, encoding: .utf8)
        try "also edited, longer than before".write(toFile: box.home + "/cfg/rep.txt", atomically: true, encoding: .utf8)
        let outcome = try SelectiveRestore.undoDetailed(undoDir!)
        try expectEqual(Set(outcome.keptBecauseChanged), ["cfg/new.txt", "cfg/rep.txt"], "both reported as changed")
        try expectEqual(try String(contentsOfFile: box.home + "/cfg/new.txt", encoding: .utf8),
                        "edited after restore, longer", "created+edited file not deleted")
        try expectEqual(try String(contentsOfFile: box.home + "/cfg/rep.txt", encoding: .utf8),
                        "also edited, longer than before", "replaced+edited file not overwritten")
    }

    /// H2: a repository git cannot read makes the snapshot incomplete, never "nothing to save".
    func test_unreadableRepositoryMakesSnapshotIncomplete() throws {
        guard Shell.git != nil else { return }
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let repo = box.home + "/GitHub/broken"
        _ = try safety.git(["init", "-q", "-b", "main", repo], box.root.path)
        try safety.write("x", to: repo + "/a.txt")
        _ = try safety.git(["add", "."], repo); _ = try safety.git(["commit", "-q", "-m", "c"], repo)
        try "garbage".write(toFile: repo + "/.git/HEAD", atomically: true, encoding: .utf8)
        let result = try safety.runEngine(safety.config(box, sources: ["GitHub"]), box, git: true)
        let record = result.manifest.git.first { $0.relativePath == "GitHub/broken" }
        try expectNotNil(record?.error, "git failure recorded: \(result.manifest.git)")
        try expect(!result.manifest.complete, "snapshot incomplete when a repo cannot be read")
    }

    /// Deleting configured sources is normal; the remaining files still get a complete backup.
    func test_deletedSourcesDoNotMakeSnapshotIncomplete() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        try safety.write("a", to: box.home + "/keep/a.txt")
        try safety.write("b", to: box.home + "/projects/b.txt")
        try safety.write("config", to: box.home + "/tool.conf")
        let cfg = safety.config(box, sources: ["keep", "projects", "tool.conf"])
        let first = try safety.runEngine(cfg, box)
        try expect(first.manifest.complete, "first run complete")
        try FileManager.default.removeItem(atPath: box.home + "/projects")
        try FileManager.default.removeItem(atPath: box.home + "/tool.conf")
        let second = try safety.runEngine(cfg, box)
        try expect(second.manifest.complete, "deleted sources are not errors: \(second.manifest.incompleteReasons)")
        try expectEqual(second.manifest.missingSources, [box.home + "/projects", box.home + "/tool.conf"],
                        "missing sources remain recorded")
        try expectEqual(second.manifest.sources, [box.home + "/keep"], "only existing sources were backed up")
        try expectEqual(try String(contentsOf: second.snapshot.appendingPathComponent("keep/a.txt"),
                                   encoding: .utf8), "a", "remaining files saved")
        try expectEqual(try String(contentsOf: first.snapshot.appendingPathComponent("projects/b.txt"),
                                   encoding: .utf8), "b", "deleted files remain in the older snapshot")
        let writer = StatusWriter(directory: box.state)
        try expectEqual(writer.read()?.lastResult, "complete", "menu no longer reports a false failure")
        try expectEqual(writer.read()?.incompleteReasons, [], "no stale missing-source error")
        try expectEqual(SnapshotCatalog.defaultForRestore(at: URL(fileURLWithPath: box.dest))?.name,
                        second.snapshot.lastPathComponent, "latest backup is usable")
        let third = try safety.runEngine(cfg, box)
        try expect(third.manifest.complete, "repeated backups work without changing the configuration")
        try safety.write("recreated", to: box.home + "/projects/new.txt")
        let fourth = try safety.runEngine(cfg, box)
        try expect(fourth.manifest.complete, "a recreated source is automatically backed up again")
        try expectEqual(try String(contentsOf: fourth.snapshot.appendingPathComponent("projects/new.txt"),
                                   encoding: .utf8), "recreated", "recreated source saved")
    }

    func test_noRemainingSourcesIsStillIncomplete() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        try safety.write("a", to: box.home + "/projects/a.txt")
        let cfg = safety.config(box, sources: ["projects"])
        let first = try safety.runEngine(cfg, box)
        try FileManager.default.removeItem(atPath: box.home + "/projects")
        let second = try safety.runEngine(cfg, box)
        try expect(!second.manifest.complete, "nothing left to back up is not success")
        try expect(second.manifest.incompleteReasons.contains { $0.contains("Nessuna") }, "empty backup explained")
        try expectEqual(SnapshotCatalog.latestComplete(at: URL(fileURLWithPath: box.dest))?.name,
                        first.snapshot.lastPathComponent, "older good backup stays the restore default")
    }

    func test_inaccessibleSourceIsNotTreatedAsDeleted() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        try safety.write("a", to: box.home + "/keep/a.txt")
        try safety.write("b", to: box.home + "/locked/projects/b.txt")
        let cfg = safety.config(box, sources: ["keep", "locked/projects"])
        let first = try safety.runEngine(cfg, box)
        try expect(first.manifest.complete, "first backup complete")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: box.home + "/locked")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: box.home + "/locked") }
        let second = try safety.runEngine(cfg, box)
        try expect(!second.manifest.complete, "a permission failure is not an intentional deletion")
        try expect(second.manifest.incompleteReasons.contains { $0.contains("locked/projects") },
                   "inaccessible source is named")
        try expect(!second.manifest.missingSources.contains(box.home + "/locked/projects"),
                   "unreadable is not missing")
    }

    func test_deletedSourcesKeepShrinkAndVolumeGuards() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        try safety.write("a", to: box.home + "/keep/a.txt")
        for index in 0..<1_000 {
            try safety.write("b", to: box.home + "/projects/f\(index)")
        }
        var cfg = safety.config(box, sources: ["keep", "projects"])
        let first = try safety.runEngine(cfg, box)
        try expect(first.manifest.complete, "baseline complete")
        try FileManager.default.removeItem(atPath: box.home + "/projects")
        let second = try safety.runEngine(cfg, box)
        try expectNotNil(second.manifest.shrinkWarning, "large losses still pause cleanup")
        try expect(!second.manifest.complete, "large losses still protect the older complete backup")

        let absentVolume = "/Volumes/mb4d-missing-source-\(UUID().uuidString)/projects"
        cfg.source.paths.append(absentVolume)
        let third = try safety.runEngine(cfg, box)
        try expect(!third.manifest.complete, "a disconnected source disk is not an intentional deletion")
        try expect(third.manifest.incompleteReasons.contains {
            $0.contains(absentVolume) && $0.contains("disco")
        }, "missing source disk explained")
    }

    /// H4: the remote branch was squash-merged and deleted; local commits sit on top of it.
    /// The bundle must still apply to a fresh clone (which never sees the deleted branch).
    func test_bundleAppliesWhenRemoteBranchWasDeleted() throws {
        guard Shell.git != nil else { return }
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let origin = box.root.appendingPathComponent("origin.git").path
        _ = try safety.git(["init", "-q", "--bare", "-b", "main", origin], box.root.path)
        let repo = box.home + "/GitHub/app"
        _ = try safety.git(["clone", "-q", origin, repo], box.root.path)
        try safety.write("1", to: repo + "/a.txt")
        _ = try safety.git(["add", "."], repo); _ = try safety.git(["commit", "-q", "-m", "base"], repo)
        _ = try safety.git(["push", "-q", "origin", "HEAD:main"], repo)
        _ = try safety.git(["remote", "set-head", "origin", "main"], repo)
        _ = try safety.git(["checkout", "-q", "-b", "feature"], repo)
        try safety.write("2", to: repo + "/b.txt")
        _ = try safety.git(["add", "."], repo); _ = try safety.git(["commit", "-q", "-m", "pushed to feature"], repo)
        _ = try safety.git(["push", "-q", "origin", "feature"], repo)
        // Deleted on the server (squash-merged); the local remote-tracking ref stays stale.
        _ = try safety.git(["--git-dir", origin, "branch", "-D", "feature"], box.root.path)
        try safety.write("3", to: repo + "/c.txt")
        _ = try safety.git(["add", "."], repo); _ = try safety.git(["commit", "-q", "-m", "local only"], repo)
        let tip = try safety.git(["rev-parse", "HEAD"], repo)

        let result = try safety.runEngine(safety.config(box, sources: ["GitHub"]), box, git: true)
        guard let record = result.manifest.git.first, let bundle = record.bundle else {
            throw TestFailure.failed("no bundle: \(result.manifest.git)")
        }
        let fresh = box.root.appendingPathComponent("fresh").path
        _ = try safety.git(["clone", "-q", origin, fresh], box.root.path)
        let url = result.snapshot.appendingPathComponent(SnapshotManifest.directoryName)
            .appendingPathComponent(GitSafety.directoryName).appendingPathComponent(bundle)
        let applied = GitSafety.apply(bundle: url, to: URL(fileURLWithPath: fresh))
        try expect(applied.ok, "bundle applies on a fresh clone: \(applied.stderr)")
        try expectEqual(try safety.git(["rev-parse", "feature"], fresh), tip, "branch restored with both commits")
    }

    /// M4: a folder where the snapshot has a file is left alone, never replaced.
    func test_typeConflictIsLeftAlone() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let snap = URL(fileURLWithPath: box.dest).appendingPathComponent("2026-10-05_000000")
        try safety.write("file", to: snap.path + "/cfg/thing")
        try safety.write("inside", to: box.home + "/cfg/thing/keep.txt")
        let plan = SelectiveRestore.plan(snapshot: snap, paths: ["cfg"], destinationRoot: box.home)
        try expectEqual(plan.items.map(\.action), [.conflict], "planned as conflict")
        _ = try SelectiveRestore.apply(plan, undoRoot: box.root.appendingPathComponent("undo"))
        try expect(FileManager.default.fileExists(atPath: box.home + "/cfg/thing/keep.txt"), "folder untouched")
    }

    /// M5: "." components and internal folders are refused.
    func test_safeRelativeRefusesTricks() throws {
        try expectNil(SelectiveRestore.safeRelative("./_environment/restore.sh"), "internal folder via ./")
        try expectNil(SelectiveRestore.safeRelative("."), "whole snapshot")
        try expectNil(SelectiveRestore.safeRelative("a/../../etc"), "..")
        try expectEqual(SelectiveRestore.safeRelative("./.warp//settings.toml"), ".warp/settings.toml", "normalised")
    }

    /// M8: within one day the complete snapshot is kept, not the later incomplete one.
    func test_retentionSlotPrefersComplete() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let dest = URL(fileURLWithPath: box.dest)
        for day in 1...4 {
            try safety.makeSnapshot(dest, "2026-09-0\(day)_100000", complete: true)
        }
        try safety.makeSnapshot(dest, "2026-09-05_090000", complete: true)
        try safety.makeSnapshot(dest, "2026-09-05_230000", complete: false)
        try safety.makeSnapshot(dest, "2026-09-06_100000", complete: true)
        try safety.makeSnapshot(dest, "2026-09-07_100000", complete: true)
        try safety.makeSnapshot(dest, "2026-09-08_100000", complete: true)
        let pruned = try RetentionManager.pruneLockedBackups(
            at: dest, policy: RetentionConfig(hourly: 0, daily: 30, weekly: 0, monthly: 1), dryRun: true)
        try expect(!pruned.contains("2026-09-05_090000"), "the complete one of the 5th is kept: \(pruned)")
        try expect(pruned.contains("2026-09-05_230000"), "the incomplete one of the 5th goes")
    }

    /// First 3.0 run on a wiped Mac: compared with the newest pre-3.0 snapshot.
    func test_shrinkAgainstUnverifiedBaseline() throws {
        try expectNotNil(SnapshotManifest.shrinkWarning(processed: 500, previous: nil, baselineFiles: 170_000),
                         "a wiped Mac is recognised against an old snapshot")
        try expectNil(SnapshotManifest.shrinkWarning(processed: 160_000, previous: nil, baselineFiles: 170_000),
                      "a normal day is not")
    }
}

/// Second review round (R1–R3).
final class ReviewRound2Tests {
    let safety = SafetyTests()

    /// R1: stopping while the queue is full must not trap (the old semaphore did).
    func test_stopMidBackupDoesNotCrash() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        for i in 0..<20_000 { try safety.write("\(i)", to: "\(box.home)/data/d\(i % 50)/f\(i)") }
        let cfg = safety.config(box, sources: ["data"])
        let writer = StatusWriter(directory: box.state)
        let out = ResultBox<BackupRunResult?>()
        let done = DispatchSemaphore(value: 0)
        Task {
            out.value = try? await BackupEngine.run(config: cfg, statusWriter: writer,
                options: BackupRunOptions(home: box.home, captureEnvironment: false, captureGit: false,
                                          captureDatabases: false, auditCoverage: false, captureApplications: false))
            done.signal()
        }
        usleep(150_000)
        BackupEngine.stop()
        let finished = done.wait(timeout: .now() + 120)
        try expect(finished == .success, "the run ends after stop")
        try expect(out.value ?? nil == nil, "a stopped run produces no snapshot")
        let leftovers = (try FileManager.default.contentsOfDirectory(atPath: box.dest)).filter { !$0.hasPrefix(".") && $0 != "rustymacbackup.lock" }
        try expectEqual(leftovers, [], "nothing that looks like a snapshot is left")
    }

    /// R2: long output is never cut.
    func test_longOutputIsComplete() throws {
        let r = Shell.run("/usr/bin/seq", ["1", "200000"])
        try expect(r.ok, "seq ran")
        let lines = r.stdout.split(separator: "\n")
        try expectEqual(lines.count, 200_000, "all lines captured")
        try expectEqual(lines.last.map(String.init), "200000", "last line present")
    }

    /// R3: an unchanged set of unpublished commits is hard-linked, not written again.
    func test_unchangedBundleIsHardLinked() throws {
        guard Shell.git != nil else { return }
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let origin = box.root.appendingPathComponent("origin.git").path
        _ = try safety.git(["init", "-q", "--bare", "-b", "main", origin], box.root.path)
        let repo = box.home + "/GitHub/app"
        _ = try safety.git(["clone", "-q", origin, repo], box.root.path)
        try safety.write("1", to: repo + "/a.txt")
        _ = try safety.git(["add", "."], repo); _ = try safety.git(["commit", "-q", "-m", "base"], repo)
        _ = try safety.git(["push", "-q", "origin", "HEAD:main"], repo)
        try safety.write("2", to: repo + "/b.txt")
        _ = try safety.git(["add", "."], repo); _ = try safety.git(["commit", "-q", "-m", "local"], repo)
        let cfg = safety.config(box, sources: ["GitHub"])
        let first = try safety.runEngine(cfg, box, git: true)
        let second = try safety.runEngine(cfg, box, git: true)
        func bundlePath(_ r: BackupRunResult) -> String? {
            r.manifest.git.first?.bundle.map { r.snapshot.appendingPathComponent(SnapshotManifest.directoryName)
                .appendingPathComponent(GitSafety.directoryName).appendingPathComponent($0).path }
        }
        guard let a = bundlePath(first), let b = bundlePath(second) else { throw TestFailure.failed("bundles missing") }
        let inodeA = (try FileManager.default.attributesOfItem(atPath: a))[.systemFileNumber] as? Int
        let inodeB = (try FileManager.default.attributesOfItem(atPath: b))[.systemFileNumber] as? Int
        try expectEqual(inodeA, inodeB, "second snapshot hard-links the same bundle")
    }
}

/// First real 3.0 run on the user's disk (2026-10-06).
final class RealRunTests {
    let safety = SafetyTests()

    /// A `.git` restored from a backup has no objects: a warning, not an incomplete snapshot.
    func test_objectlessGitIsAWarning() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        try safety.write("ref: refs/heads/main\n", to: box.home + "/GitHub/copy/.git/HEAD")
        try safety.write("[core]\n", to: box.home + "/GitHub/copy/.git/config")
        try safety.write("x", to: box.home + "/GitHub/copy/a.txt")
        let result = try safety.runEngine(safety.config(box, sources: ["GitHub"]), box, git: true)
        let record = result.manifest.git.first { $0.relativePath == "GitHub/copy" }
        try expectNil(record?.error, "no error for an objectless copy")
        try expectNotNil(record?.warnings, "but a warning")
        try expect(result.manifest.complete, "snapshot complete: \(result.manifest.incompleteReasons)")
    }

    /// Repositories in iCloud Documents with no remote (2026-11-28): git fails with EDEADLK on
    /// evicted object files. Those files are found by lstat (loose objects included) and
    /// fetched before one retry; any other failure is not mistaken for it.
    func test_cloudOnlyGitObjectsAreFoundForDownload() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let repo = URL(fileURLWithPath: box.home + "/Documents/app")
        let objects = repo.path + "/.git/objects"
        try safety.write("x", to: objects + "/pack/pack-1.pack")
        try safety.write("x", to: objects + "/ab/cdef01")
        try safety.write("x", to: objects + "/ab/cdef02")
        let evicted: Set = [objects + "/ab/cdef02", objects + "/pack/pack-1.pack"]
        try expectEqual(GitSafety.cloudOnlyObjects(repo, isCloudOnly: { evicted.contains($0) }).sorted(),
                        evicted.sorted(), "evicted loose objects and packs are both found")
        try expectEqual(GitSafety.cloudOnlyObjects(repo, isCloudOnly: { $0 == objects + "/ab" }),
                        [objects + "/ab"], "a cloud-only folder is returned whole, not listed")
        // 2026-12-09: HEAD and config evicted too, git said "not a git repository".
        try safety.write("ref: refs/heads/main", to: repo.path + "/.git/HEAD")
        try safety.write("[core]", to: repo.path + "/.git/config")
        let metadata: Set = [repo.path + "/.git/HEAD", repo.path + "/.git/config", objects + "/ab/cdef01"]
        try expectEqual(GitSafety.cloudOnlyMetadata(repo, isCloudOnly: { metadata.contains($0) }),
                        [repo.path + "/.git/HEAD", repo.path + "/.git/config"].sorted(),
                        "evicted HEAD and config are found; the object store is left to cloudOnlyObjects")
        try expect(GitSafety.isCloudDeadlock("fatal: mmap failed: Resource deadlock avoided"), "EDEADLK recognized")
        try expect(!GitSafety.isCloudDeadlock("fatal: bad object"), "another failure is not")
        try expect(GitSafety.download(objects + "/ab/cdef01"), "reading a local file succeeds and changes nothing")
        try expectEqual(try String(contentsOfFile: objects + "/ab/cdef01", encoding: .utf8), "x", "content untouched")
    }

    /// A WAL database is copied (read-only open used to fail with "unable to open").
    func test_walDatabaseIsCopied() throws {
        guard let sqlite = DatabaseDumps.sqlite3 else { return }
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let db = box.home + "/app/history.db"
        try FileManager.default.createDirectory(atPath: box.home + "/app", withIntermediateDirectories: true)
        let made = Shell.run(sqlite, [db, "pragma journal_mode=wal; create table t(x); insert into t values (1),(2);"])
        try expect(made.ok, "fixture: \(made.stderr)")
        var cfg = safety.config(box, sources: ["app"])
        cfg.databases.sqlite = [db]
        let result = try safety.runEngine(cfg, box)
        let record = result.manifest.databases.first
        try expectNil(record?.error, "WAL database copied: \(String(describing: record))")
        try expect(result.manifest.complete, "complete: \(result.manifest.incompleteReasons)")
    }
}

/// Feedback 2026-10-07: "Aggiungi" on every suggestion added secrets, parked copies and
/// browser-profile databases. None of these may be suggested.
final class CoverageNoiseTests {
    let safety = SafetyTests()

    func test_noSecretsParkedCopiesOrToolDatabases() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        try safety.write("token", to: box.home + "/.azure/msal_token_cache.json")
        try safety.write("x", to: box.home + "/GitHub/_copia-parziale/a.txt")
        try safety.write("x", to: box.home + "/GitHub/real-project/a.txt")
        try safety.write("x", to: box.home + "/.tool/state.db")
        try safety.write("x", to: box.home + "/.scout/m-playwright-profiles/p/Default/load.db")
        try safety.write("x", to: box.home + "/work/app/runtime/history.db")
        try safety.write("x", to: box.home + "/GitHub/repo-worktree/a.txt")
        try safety.write("gitdir: /elsewhere/.git/worktrees/x\n", to: box.home + "/GitHub/repo-worktree/.git")
        let cfg = safety.config(box, sources: [".tool", ".scout", "work"])
        let paths = Set(CoverageAuditor.audit(config: cfg, home: box.home).map(\.path))
        try expect(paths.contains { $0.hasSuffix("/GitHub/real-project") }, "real project suggested: \(paths)")
        try expect(paths.contains { $0.hasSuffix("/work/app/runtime/history.db") }, "project database suggested: \(paths)")
        for noise in ["/.azure", "/_copia-parziale", "/.tool/state.db", "/load.db", "/repo-worktree"] {
            try expect(!paths.contains { $0.hasSuffix(noise) }, "\(noise) must not be suggested: \(paths)")
        }
    }
}

/// 2026-10-07: confirming the picker dropped ~/Obsidian and ~/actions-runners and "Tutti"
/// added the SSH private key.
final class PickerTests {
    func test_configuredFoldersSurviveThePicker() throws {
        try MainActor.assumeIsolated {
            let enabled: Set<String> = ["~/Obsidian", "~/actions-runners", "~/.zshrc"]
            let model = TreeSelectionModel(mode: .backup, enabledPaths: enabled)
            let selected = Set(model.selectedPaths)
            try expect(selected.contains("~/Obsidian"), "Obsidian kept: \(selected.sorted().prefix(20))")
            try expect(selected.contains("~/actions-runners"), "actions-runners kept")
        }
    }

    func test_selectAllSkipsCredentials() throws {
        try MainActor.assumeIsolated {
            let model = TreeSelectionModel(mode: .backup, enabledPaths: ["~/.zshrc"])
            model.selectAll()
            let sensitive = model.categories.flatMap(\.items).filter(\.sensitive).flatMap(\.paths)
            for path in sensitive {
                try expect(!model.checkedPaths.contains(path), "\(path) must not be selected by Tutti")
            }
        }
    }
}
