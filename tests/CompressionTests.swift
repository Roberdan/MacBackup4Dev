import CryptoKit
import Darwin
import Foundation

/// Transparent compression of new copies: the backup must read exactly as before.
struct CompressionTests {
    let safety = SafetyTests()

    private func text(_ bytes: Int, seed: Int = 1) -> Data {
        var data = Data()
        var i = seed
        while data.count < bytes { data.append(Data("line \(i) value \(i &* 7919 % 10_007)\n".utf8)); i += 1 }
        return data.prefix(bytes)
    }

    private func noise(_ bytes: Int) -> Data {
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, bytes) }
        return data
    }

    private func info(_ path: String) throws -> stat { try AppInventory.metadata(URL(fileURLWithPath: path)) }
    private func isCompressed(_ path: String) throws -> Bool { try info(path).st_flags & UInt32(UF_COMPRESSED) != 0 }
    private func hash(_ path: String) throws -> String {
        SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: path))).map { String(format: "%02x", $0) }.joined()
    }

    /// Files of every kind the format treats differently, below `home/data`.
    private func makeFiles(_ home: String) throws -> [String] {
        let root = home + "/data"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let files: [(String, Data)] = [
            ("inline.txt", Data(repeating: 65, count: 20_000)), ("chunk.txt", text(65_536)),
            ("chunks.txt", text(3 * 65_536)), ("large.txt", text(3_000_001)),
            // A chunk that does not shrink between chunks that do.
            ("mixed.bin", text(1_500_000) + noise(200_000) + text(400_000)),
            ("small.txt", text(5_000)), ("noise.bin", noise(300_000)), ("photo.jpg", text(100_000)), ("empty", Data()),
            ("locked.txt", text(90_000)),
        ]
        for (index, file) in files.enumerated() {
            let path = root + "/" + file.0
            try file.1.write(to: URL(fileURLWithPath: path))
            var times = [timespec(tv_sec: 1_700_000_000, tv_nsec: 0), timespec(tv_sec: 1_700_000_000 + index, tv_nsec: 123_456_789)]
            try expectEqual(utimensat(AT_FDCWD, path, &times, 0), 0, "fixture date")
        }
        try expect(Shell.run("/usr/bin/xattr", ["-w", "com.example.note", "kept", root + "/large.txt"]).ok, "fixture attribute")
        try expectEqual(chmod(root + "/locked.txt", 0o440), 0, "fixture mode")
        return files.map(\.0)
    }

    private func run(_ config: Config, _ box: SafetyTests.Sandbox,
                     compress: @escaping StoreCompression.Compress = { try FileCompression.compress($0) }) throws -> BackupRunResult {
        var options = BackupRunOptions(home: box.home, captureEnvironment: false, captureGit: false,
                                       captureDatabases: false, auditCoverage: false, captureApplications: false)
        options.compressFile = compress
        let runOptions = options
        let outcome = ResultBox<Result<BackupRunResult?, Error>>()
        let done = DispatchSemaphore(value: 0)
        Task {
            do { outcome.value = .success(try await BackupEngine.run(config: config, statusWriter: StatusWriter(directory: box.state), options: runOptions)) }
            catch { outcome.value = .failure(error) }
            done.signal()
        }
        done.wait()
        guard let result = try outcome.value!.get() else { throw TestFailure.failed("backup cancelled") }
        return result
    }

    private func compressedConfig(_ box: SafetyTests.Sandbox) -> Config {
        var config = safety.config(box, sources: ["data"])
        config.performance.compress = true
        return config
    }

    func test_copiesReadBackIdenticalAndAreReusedByTheNextBackup() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let names = try makeFiles(box.home)
        let before = try names.map { try info(box.home + "/data/" + $0) }
        let first = try run(compressedConfig(box), box)
        try expect(first.manifest.complete, "complete: \(first.manifest.incompleteReasons)")
        for (index, name) in names.enumerated() {
            let source = box.home + "/data/" + name, saved = first.snapshot.path + "/data/" + name
            try expectEqual(try hash(saved), try hash(source), "\(name): same bytes")
            let copy = try info(saved), original = try info(source)
            try expectEqual(copy.st_size, original.st_size, "\(name): same size")
            try expect(HardLinker.shouldHardLink(sourcePath: source, sourceSize: UInt64(original.st_size),
                sourceMtime: Date(timeIntervalSince1970: Double(original.st_mtimespec.tv_sec) + Double(original.st_mtimespec.tv_nsec) / 1e9),
                previousBackupPath: saved), "\(name): same date for the next backup")
            try expectEqual(copy.st_mode, original.st_mode, "\(name): same mode")
            try expectEqual(original.st_ino, before[index].st_ino, "\(name): the source is not replaced")
            try expectEqual(original.st_ctimespec.tv_nsec, before[index].st_ctimespec.tv_nsec, "\(name): the source is not changed")
            let expected = !["small.txt", "noise.bin", "photo.jpg", "empty"].contains(name)
            try expectEqual(try isCompressed(saved), expected, "\(name): compressed only when it is worth it")
        }
        try expectEqual(Shell.run("/usr/bin/xattr", ["-p", "com.example.note", first.snapshot.path + "/data/large.txt"]).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines), "kept", "attributes survive")
        let gained = first.manifest.compression
        try expectEqual(gained?.files, 6, "counted in the manifest")
        try expectEqual(gained?.failures, 0, "no failure")
        try expect(gained!.storedBytes < gained!.plainBytes / 2, "and really smaller: \(gained!)")
        try expectEqual(SpaceBudget.added(by: first.manifest), first.manifest.bytesCopied - gained!.savedBytes, "growth counts the real space")
        try expectEqual(try FileManager.default.contentsOfDirectory(atPath: first.snapshot.path + "/data").count, names.count, "no temporary left")

        let second = try run(compressedConfig(box), box) { path in throw TestFailure.failed("compressed again: \(path)") }
        try expectEqual(second.manifest.filesCopied, 0, "nothing copied again")
        try expectNil(second.manifest.compression, "nothing compressed again")
        for name in names {
            try expectEqual(try info(second.snapshot.path + "/data/" + name).st_ino, try info(first.snapshot.path + "/data/" + name).st_ino,
                            "\(name): the same file in both snapshots")
        }
    }

    func test_restoreAndUndoGiveBackTheOriginals() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let names = try makeFiles(box.home)
        let hashes = try names.map { try hash(box.home + "/data/" + $0) }
        let snapshot = try run(compressedConfig(box), box).snapshot

        let edited = box.home + "/data/large.txt"
        try "my newer work".write(toFile: edited, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(atPath: box.home + "/data/mixed.bin")
        let undoRoot = box.root.appendingPathComponent("undo")
        let plan = SelectiveRestore.plan(snapshot: snapshot, paths: ["data"], destinationRoot: box.home)
        let (result, undoDirectory) = try SelectiveRestore.apply(plan, undoRoot: undoRoot)
        try expectEqual(result.failed, 0, "restore works")
        for (name, original) in zip(names, hashes) { try expectEqual(try hash(box.home + "/data/" + name), original, "\(name) restored") }
        try expectEqual(try info(edited).st_size, 3_000_001, "size of a normal file")

        _ = try SelectiveRestore.undo(undoDirectory!)
        try expectEqual(try String(contentsOfFile: edited, encoding: .utf8), "my newer work", "undo gives the newer file back")
        try expect(!FileManager.default.fileExists(atPath: box.home + "/data/mixed.bin"), "undo removes what the restore created")

        let target = box.root.appendingPathComponent("legacy")
        let legacy = RestoreEngine.restore(snapshotURL: snapshot, items: ["data"], destinationOverrides: ["data": target.path])
        try expectEqual(legacy.restored, 1, "whole-path restore works")
        for (name, original) in zip(names, hashes) { try expectEqual(try hash(target.path + "/data/" + name), original, "\(name) restored whole") }
        // Writing into a restored file is ordinary use and must not touch the snapshot.
        let handle = try FileHandle(forWritingTo: target.appendingPathComponent("data/large.txt"))
        try handle.seekToEnd(); try handle.write(contentsOf: Data("more".utf8)); try handle.close()
        try expectEqual(try info(target.path + "/data/large.txt").st_size, 3_000_005, "a restored file can be edited")
        try expectEqual(try hash(snapshot.path + "/data/large.txt"), hashes[names.firstIndex(of: "large.txt")!], "the backup is untouched")
    }

    func test_signedAppStaysValidCompressedAndRestored() throws {
        let fixture = try AppTestFixture(); defer { fixture.cleanup() }
        let app = try fixture.app(signed: true)
        try fixture.write(String(decoding: text(400_000), as: UTF8.self), app.path + "/Contents/Resources/strings.txt")
        try expect(Shell.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path]).ok, "signing the fixture")
        var config = fixture.config
        config.performance.compress = true
        let result = try fixture.backup(config: config)
        try expect(result.manifest.complete, "complete: \(result.manifest.incompleteReasons)")
        try expect((result.manifest.applicationCompression?.files ?? 0) >= 2, "app files are compressed too")
        let saved = result.snapshot.appendingPathComponent("_rustymacbackup/applications/system/Shoji.app")
        try expect(try isCompressed(saved.path + "/Contents/MacOS/Shoji"), "the executable itself")
        try expect(try AppBundleCopy.isSigned(saved), "the signature of the compressed copy is valid")
        try expectEqual(try AppBundleCopy.fingerprint(saved), try AppBundleCopy.fingerprint(app), "same contents")
        let entry = try AppCapture.read(from: result.snapshot)!.entries[0]
        _ = try AppRestore.restore(entry, snapshot: result.snapshot, roots: fixture.restoreRoots, home: fixture.restoreHome, running: { _ in false })
        let restored = fixture.restoreRoots[0].url.appendingPathComponent("Shoji.app")
        try expect(try AppBundleCopy.isSigned(restored), "and so is the restored app")
        try expectEqual(try AppBundleCopy.fingerprint(restored), try AppBundleCopy.fingerprint(app), "restored whole")

        let next = try fixture.backup(config: config)
        try expectEqual(try info(next.snapshot.path + "/_rustymacbackup/applications/system/Shoji.app/Contents/MacOS/Shoji").st_ino,
                        try info(saved.path + "/Contents/MacOS/Shoji").st_ino, "the unchanged app is reused")
    }

    func test_anyFailureKeepsThePlainCopy() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let names = try makeFiles(box.home)
        let result = try run(compressedConfig(box), box) { _ in throw POSIXError(.ENOSPC) }
        try expect(result.manifest.complete, "never an incomplete snapshot: \(result.manifest.incompleteReasons)")
        try expectEqual(result.manifest.compression?.failures, names.count, "failures are counted")
        for name in names {
            try expectEqual(try hash(result.snapshot.path + "/data/" + name), try hash(box.home + "/data/" + name), "\(name): plain copy kept")
        }

        // A real refusal by macOS, half way: the twin cannot be created.
        let folder = box.root.appendingPathComponent("closed").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try text(100_000).write(to: URL(fileURLWithPath: folder + "/a.txt"))
        let original = try hash(folder + "/a.txt")
        chmod(folder, 0o555); defer { chmod(folder, 0o755) }
        do { _ = try FileCompression.compress(folder + "/a.txt"); try fail("a closed folder must refuse") }
        catch let error as NSError where error.domain == NSPOSIXErrorDomain {}
        try expectEqual(try hash(folder + "/a.txt"), original, "contents untouched")
        try expect(!(try isCompressed(folder + "/a.txt")), "still the plain copy")
    }

    func test_sharedAndLockedFilesAreNeverRewritten() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let path = box.root.appendingPathComponent("a.txt").path
        try text(100_000).write(to: URL(fileURLWithPath: path))
        try HardLinker.hardLink(from: path, to: path + ".link")
        let shared = try FileCompression.compress(path)
        try expectNil(shared, "a file with two links belongs to another snapshot too")
        unlink(path + ".link")
        chflags(path, UInt32(UF_IMMUTABLE))
        let locked = try FileCompression.compress(path)
        chflags(path, 0)
        try expectNil(locked, "a locked file stays as it is")
        let first = try FileCompression.compress(path), second = try FileCompression.compress(path)
        try expectNotNil(first, "the same file is compressed otherwise")
        try expectNil(second, "and only once")
    }

    func test_cloudOnlyFileIsStillLinkedWithoutCompressing() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        _ = try makeFiles(box.home)
        let first = try run(compressedConfig(box), box)
        let source = box.home + "/data/large.txt", saved = first.snapshot.path + "/data/large.txt"
        let metadata = try info(source)
        let entry = FileEntry(relativePath: "data/large.txt", absolutePath: source, size: UInt64(metadata.st_size),
                              mtime: Date(timeIntervalSince1970: Double(metadata.st_mtimespec.tv_sec) + Double(metadata.st_mtimespec.tv_nsec) / 1e9))
        let target = box.root.appendingPathComponent("next/data/large.txt").path
        let compression = StoreCompression { _ in throw TestFailure.failed("must not run") }
        let outcome = ResultBox<FileResult>()
        let done = DispatchSemaphore(value: 0)
        Task {
            outcome.value = await BackupEngine.processFile(entry: entry, destFile: target, prevFile: saved,
                                                           compression: compression, isCloudOnly: { _ in true })
            done.signal()
        }
        done.wait()
        guard case .hardlinked = outcome.value! else { throw TestFailure.failed("linked, got \(outcome.value!)") }
        try expectEqual(try info(target).st_ino, try info(saved).st_ino, "the compressed copy is shared")
        try expectEqual(compression.summary, StoreCompression.Summary(), "no compression attempted")
    }

    /// On by default only in an encrypted store; read back after closing it, so from the disk.
    func test_encryptedStoreCompressesByDefaultAndExFATNever() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let names = try makeFiles(box.home)
        let store = EncryptedStore.Setup(container: box.root.appendingPathComponent("disk/\(EncryptedStore.imageName)").path,
                                         volume: "MB4DTest-\(UUID().uuidString.prefix(6).lowercased())")
        try FileManager.default.createDirectory(atPath: (store.container as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        defer { EncryptedStore.close(store, force: true) }
        try EncryptedStore.create(store, password: "una frase lunga", sizeBytes: 5 * 1_073_741_824)
        try EncryptedStore.open(store, password: "una frase lunga")
        try FileManager.default.createDirectory(atPath: store.destination, withIntermediateDirectories: true)
        var config = safety.config(box, sources: ["data"])
        try expect(!StoreCompression.isEnabled(config), "a plain folder is not compressed unless asked")
        config.destination.path = store.destination
        config.encryption = EncryptionConfig(container: store.container, volume: store.volume)
        try expect(StoreCompression.isEnabled(config), "an encrypted store is")
        let result = try run(config, box)
        try expectEqual(result.manifest.compression?.files, 6, "compressed by default")
        config.performance.compress = false
        try expect(!StoreCompression.isEnabled(config), "false turns it off")
        try expect(EncryptedStore.close(store), "closes")
        try EncryptedStore.open(store, password: "una frase lunga")
        for name in names {
            try expectEqual(try hash(result.snapshot.path + "/data/" + name), try hash(box.home + "/data/" + name), "\(name) after reopening")
        }

        let image = box.root.appendingPathComponent("exfat").path, mount = box.root.appendingPathComponent("exfat-disk").path
        try FileManager.default.createDirectory(atPath: mount, withIntermediateDirectories: true)
        try expect(Shell.run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "40m", "-fs", "ExFAT", "-volname", "MB4DEX", image]).ok, "ExFAT image")
        try expect(Shell.run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", mount, image + ".dmg"]).ok, "ExFAT mounted")
        defer { _ = Shell.run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount]) }
        config.destination.path = mount
        config.performance.compress = true
        try expect(!StoreCompression.isEnabled(config), "ExFAT cannot hold compressed files, whatever the settings")
        try HardLinker.copyFile(from: result.snapshot.path + "/data/large.txt", to: mount + "/large.txt")
        try expectEqual(try hash(mount + "/large.txt"), try hash(box.home + "/data/large.txt"), "a restore to ExFAT gives a normal file")
    }

    func test_settingSurvivesSavingAndIsAbsentUnlessChosen() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let url = box.root.appendingPathComponent("config.toml")
        var config = safety.config(box, sources: ["data"])
        for value in [nil, true, false] as [Bool?] {
            config.performance.compress = value
            try config.save(to: url)
            try expectEqual(try Config.load(from: url).performance.compress, value, "compress = \(String(describing: value))")
        }
    }

    func test_measureOnlyReadsTheFolder() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let names = try makeFiles(box.home)
        let data = URL(fileURLWithPath: box.home + "/data")
        let before = try names.map { try hash(data.path + "/" + $0) }
        let work = box.root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let result = try CompressionMeasure.run(folder: data, workspace: work, limitBytes: .max / 2)
        try expectEqual(result.total.files, names.count, "every file measured")
        try expectEqual(result.total.compressed, 6, "same rules as the backup")
        try expect(result.total.stored < result.total.plain, "a gain is reported")
        try expectEqual(try names.map { try hash(data.path + "/" + $0) }, before, "the folder is unchanged")
        try expect(try names.allSatisfy { !(try isCompressed(data.path + "/" + $0)) }, "and not compressed itself")
        try expectEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), [], "nothing left behind")
        try expect(try CompressionMeasure.run(folder: data, workspace: work, limitBytes: 100_000).truncated, "the limit is said")
    }
}
