import Foundation
import Darwin

final class BackupOptimizationTests {
    func test_backgroundPolicyNeverRaisesExistingPriority() throws {
        try expectEqual(BackupEngine.WORK_PRIORITY, .background, "All backup callers share background priority")
        try expectEqual(BackupEngine.MAX_WORKERS, 4, "Copy concurrency is bounded conservatively")
        for previous in [IOPOL_DEFAULT, IOPOL_STANDARD, IOPOL_UTILITY] {
            try expectEqual(IOPriority.backupPolicy(onBattery: false, previous: previous), IOPOL_UTILITY,
                            "AC does not mean foreground I/O")
        }
        for previous in [IOPOL_PASSIVE, IOPOL_THROTTLE] {
            try expectEqual(IOPriority.backupPolicy(onBattery: false, previous: previous), previous,
                            "Keep stricter scheduled priority")
        }
        try expectEqual(IOPriority.backupPolicy(onBattery: true, previous: IOPOL_DEFAULT), IOPOL_THROTTLE,
                        "Battery keeps throttling")
    }

    func test_diskPolicyUsesSDKAndRestores() throws {
        let previous = try IOPriority.beginBackup(onBattery: false)
        var failure: Error?
        do {
            try expectEqual(getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS),
                            IOPriority.backupPolicy(onBattery: false, previous: previous),
                            "Real process policy uses the disk constant")
        } catch { failure = error }
        try IOPriority.setDiskPolicy(previous)
        try expectEqual(getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS), previous,
                        "Previous process policy restored")
        if let failure { throw failure }
    }

    func test_directoryPreparationIsConcurrentAndRunScoped() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directories = BackupDirectories()
        let path = root.appendingPathComponent("snapshot/nested").path
        let failures = ResultBox<[Error]>()
        failures.value = []
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            do { try directories.prepare(path) }
            catch { lock.withLock { failures.value?.append(error) } }
        }
        try expectEqual(failures.value?.count, 0, "Concurrent directory preparation succeeds")
        try FileManager.default.removeItem(atPath: path)
        let nextRun = BackupDirectories()
        try nextRun.prepare(path)
        try expect(FileManager.default.fileExists(atPath: path), "A new run never trusts an old directory cache")
    }

    func test_directoryFailuresAreNotCached() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("parent")
        try "file".write(to: parent, atomically: true, encoding: .utf8)
        let directories = BackupDirectories()
        let path = parent.appendingPathComponent("child").path
        var refused = false
        do { try directories.prepare(path) }
        catch { refused = true }
        try expect(refused, "File-directory conflict is reported")
        try FileManager.default.removeItem(at: parent)
        try directories.prepare(path)
        try expect(FileManager.default.fileExists(atPath: path), "A failed preparation never poisons the cache")
    }

    func test_copyRecreatesRemovedCachedDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        try "keep this".write(to: source, atomically: true, encoding: .utf8)
        let parent = root.appendingPathComponent("snapshot/nested")
        let directories = BackupDirectories()
        try directories.prepare(parent.path)
        try FileManager.default.removeItem(at: parent)
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        guard let size = attributes[.size] as? UInt64, let mtime = attributes[.modificationDate] as? Date else {
            throw TestFailure.failed("Source metadata missing")
        }
        let result = ResultBox<FileResult>()
        let done = DispatchSemaphore(value: 0)
        let destination = parent.appendingPathComponent("saved.txt")
        Task {
            result.value = await BackupEngine.processFile(
                entry: FileEntry(relativePath: "source.txt", absolutePath: source.path, size: size, mtime: mtime),
                destFile: destination.path, prevFile: nil, directories: directories)
            done.signal()
        }
        try expect(done.wait(timeout: .now() + 10) == .success, "Copy finishes without deadlock")
        guard case .copied = result.value else { throw TestFailure.failed("Removed directory must be recreated") }
        try expectEqual(try String(contentsOf: destination, encoding: .utf8), "keep this", "Copy preserves data")
        try expectEqual(try String(contentsOf: source, encoding: .utf8), "keep this", "Source is never modified")
    }

    func test_failedCopiesNeverTriggerPostSaveDisappearanceGuard() throws {
        let box = try SafetyTests().makeSandbox()
        defer { SafetyTests().cleanup(box) }
        let result = ResultBox<FileResult>()
        let done = DispatchSemaphore(value: 0)
        Task {
            result.value = await BackupEngine.processFile(
                entry: FileEntry(relativePath: "deleted.txt", absolutePath: box.home + "/deleted.txt",
                                 size: 1, mtime: Date()),
                destFile: box.dest + "/deleted.txt", prevFile: nil)
            done.signal()
        }
        try expect(done.wait(timeout: .now() + 10) == .success, "failed copy finishes")
        // Deleted between scan and copy: nothing left to save, recorded with its reason (4.4.1).
        guard let gone = result.value, case .skipped(_, let reason) = gone,
              reason == BackupEngine.deletedDuringBackupReason else {
            throw TestFailure.failed("a file deleted before its copy is recorded, not an error: \(String(describing: result.value))")
        }
        try expect(!gone.savedFile, "a deleted file is not a source lost after a successful save")
        // Moved to iCloud (its placeholder is there): still an error, the data is not on the Mac.
        try SafetyTests().write("", to: box.home + "/.evicted.txt.icloud")
        let evicted = ResultBox<FileResult>()
        let second = DispatchSemaphore(value: 0)
        Task {
            evicted.value = await BackupEngine.processFile(
                entry: FileEntry(relativePath: "evicted.txt", absolutePath: box.home + "/evicted.txt",
                                 size: 1, mtime: Date()),
                destFile: box.dest + "/evicted.txt", prevFile: nil)
            second.signal()
        }
        try expect(second.wait(timeout: .now() + 10) == .success, "second copy finishes")
        guard let failure = evicted.value, case .error = failure else {
            throw TestFailure.failed("a file iCloud moved off the Mac remains a reported error")
        }
        try expect(!failure.savedFile, "a failed copy is not a source lost after a successful save")
        var stats = BackupStats()
        var errors: [(path: String, error: Error)] = []
        var skips: [(path: String, reason: String)] = []
        BackupEngine.processResult(failure, stats: &stats, errors: &errors, skips: &skips)
        try expectEqual(errors.count, 1, "real copy failures remain visible and prevent completeness")
        try expect(FileResult.copied(bytes: 1).savedFile, "successful copies retain the disappearance guard")
        try expect(FileResult.hardlinked.savedFile, "successful hard links retain the disappearance guard")
        try expect(!FileResult.skipped(path: "cache", reason: "excluded").savedFile, "skips never claim a saved file")
    }

    /// 2026-12-09: macOS moved 37,099 Documents files to iCloud only and each one was an error.
    /// Unchanged ones are linked from the previous copy (which is what gets inspected); a
    /// changed one is downloaded and copied.
    func test_cloudOnlyFilesAreSavedFromThePreviousCopyOrDownloaded() throws {
        let box = try SafetyTests().makeSandbox()
        defer { SafetyTests().cleanup(box) }
        let s = SafetyTests()
        func run(_ name: String, prev: String?, complete: String? = nil, guardActive: Bool = true) throws -> FileResult {
            let source = box.home + "/" + name
            let attributes = try FileManager.default.attributesOfItem(atPath: source)
            let entry = FileEntry(relativePath: name, absolutePath: source,
                                  size: attributes[.size] as? UInt64 ?? 0,
                                  mtime: attributes[.modificationDate] as? Date ?? Date())
            let result = ResultBox<FileResult>()
            let done = DispatchSemaphore(value: 0)
            Task {
                result.value = await BackupEngine.processFile(entry: entry, destFile: box.dest + "/new/" + name,
                    prevFile: prev, completeFile: complete, protectionGuard: RightsManagementGuard(isActive: guardActive),
                    isCloudOnly: { $0 == source })
                done.signal()
            }
            guard done.wait(timeout: .now() + 10) == .success, let value = result.value else {
                throw TestFailure.failed("processFile finishes")
            }
            return value
        }
        func copyAsPrevious(_ name: String) throws -> String {
            let prev = box.dest + "/old/" + name
            try FileManager.default.createDirectory(atPath: box.dest + "/old", withIntermediateDirectories: true)
            try HardLinker.copyFile(from: box.home + "/" + name, to: prev)
            let mtime = try FileManager.default.attributesOfItem(atPath: box.home + "/" + name)[.modificationDate] as! Date
            HardLinker.preserveModificationTime(at: prev, mtime: mtime)
            return prev
        }
        // Unchanged and unreadable here (stands in for a file that cannot be read without iCloud).
        try s.write("stable", to: box.home + "/stable.txt")
        let stablePrev = try copyAsPrevious("stable.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: box.home + "/stable.txt")
        guard case .hardlinked = try run("stable.txt", prev: stablePrev) else {
            throw TestFailure.failed("an unchanged cloud-only file is linked from its previous copy")
        }
        try expectEqual(try String(contentsOfFile: box.dest + "/new/stable.txt", encoding: .utf8), "stable",
                        "the linked copy holds the content")
        try FileManager.default.removeItem(atPath: box.dest + "/new/stable.txt")
        // The newest snapshot lacks it (that run failed on it): the last complete one is used.
        guard case .hardlinked = try run("stable.txt", prev: box.dest + "/missing/stable.txt", complete: stablePrev) else {
            throw TestFailure.failed("an unchanged cloud-only file is linked from the last complete snapshot")
        }
        // The exclusion still applies: the previous copy is inspected.
        try s.write("protected", to: box.home + "/doc.pfile")
        let pfilePrev = try copyAsPrevious("doc.pfile")
        guard case .skipped = try run("doc.pfile", prev: pfilePrev) else {
            throw TestFailure.failed("a rights-managed cloud-only file stays excluded")
        }
        // New: no previous copy, it is read (downloaded) and copied.
        try s.write("fresh", to: box.home + "/fresh.txt")
        guard case .copied = try run("fresh.txt", prev: nil) else {
            throw TestFailure.failed("a new cloud-only file is downloaded and copied")
        }
        // Changed and unreadable: never linked from a stale copy, so it stays a visible error.
        try s.write("old", to: box.home + "/changed.txt")
        let changedPrev = try copyAsPrevious("changed.txt")
        try s.write("newer content", to: box.home + "/changed.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: box.home + "/changed.txt")
        guard case .error = try run("changed.txt", prev: changedPrev) else {
            throw TestFailure.failed("a changed file that cannot be read is an error, never an old copy")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: box.home + "/stable.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: box.home + "/changed.txt")
    }

    func test_previousMetadataRejectsSymlinksAndKeepsTolerance() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = root.appendingPathComponent("previous")
        try "hello".write(to: previous, atomically: true, encoding: .utf8)
        let attributes = try FileManager.default.attributesOfItem(atPath: previous.path)
        guard let mtime = attributes[.modificationDate] as? Date else {
            throw TestFailure.failed("Previous metadata missing")
        }
        for (delta, matches) in [(0.0, true), (0.0005, true), (-0.0005, true), (0.002, false), (-0.002, false)] {
            try expectEqual(HardLinker.shouldHardLink(sourcePath: "", sourceSize: 5,
                            sourceMtime: mtime.addingTimeInterval(delta), previousBackupPath: previous.path),
                            matches, "Metadata keeps millisecond tolerance")
        }
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: previous)
        try expect(!HardLinker.shouldHardLink(sourcePath: "", sourceSize: 5, sourceMtime: mtime,
                                             previousBackupPath: link.path), "Never reuse a symlink as a regular file")
        try expect(!HardLinker.shouldHardLink(sourcePath: "", sourceSize: 5, sourceMtime: mtime,
                                             previousBackupPath: root.path), "Never reuse a directory as a file")
    }
}
