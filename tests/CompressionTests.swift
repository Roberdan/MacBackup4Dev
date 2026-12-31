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
    /// Whether a compressed copy was made.
    private func copies(from source: String, to target: String) throws -> Bool { try FileCompression.copy(from: source, to: target) != nil }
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
                     copy: @escaping StoreCompression.Copy = { try FileCompression.copy(from: $0, to: $1) }) throws -> BackupRunResult {
        var options = BackupRunOptions(home: box.home, captureEnvironment: false, captureGit: false,
                                       captureDatabases: false, auditCoverage: false, captureApplications: false)
        options.copyCompressed = copy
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

        let second = try run(compressedConfig(box), box) { path, _ in throw TestFailure.failed("compressed again: \(path)") }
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

    func test_anyFailureLeavesTheUsualCopy() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let names = try makeFiles(box.home)
        // Fails before writing, half way through the resource fork, and because the compressed file
        // was damaged after it was written: always the usual copy, never a leftover.
        let failures: [(String, StoreCopy)] = [
            ("at once", { _, _ in throw POSIXError(.ENOSPC) }),
            ("half way", { source, target in
                try FileCompression.copy(from: source, to: target) { if $0 == 0 || $0 == 25 { throw POSIXError(.ENOSPC) } }
            }),
            ("damaged", { source, target in
                guard source.hasSuffix("/mixed.bin") else { return nil }
                return try FileCompression.copy(from: source, to: target) { chunk in
                    if chunk == 40 { try self.damageTemporary(beside: target) }
                }
            }),
        ]
        // Enough incompressible data for a first write before the last chunk.
        try (text(1_500_000) + noise(1_200_000) + text(2_000_000)).write(to: URL(fileURLWithPath: box.home + "/data/mixed.bin"))
        for (label, copy) in failures {
            let result = try run(compressedConfig(box), box, copy: copy)
            try expect(result.manifest.complete, "\(label): never an incomplete snapshot: \(result.manifest.incompleteReasons)")
            try expect((result.manifest.compression?.failures ?? 0) > 0, "\(label): failures are counted")
            try expectEqual(result.manifest.compression?.files, 0, "\(label): nothing compressed")
            for name in names {
                let saved = result.snapshot.path + "/data/" + name
                try expectEqual(try hash(saved), try hash(box.home + "/data/" + name), "\(label): \(name) saved")
                try expect(!(try isCompressed(saved)), "\(label): \(name) is the usual copy")
            }
            try expectEqual(try FileManager.default.contentsOfDirectory(atPath: result.snapshot.path + "/data").sorted(), names.sorted(),
                            "\(label): no temporary left")
            try FileManager.default.removeItem(at: result.snapshot)
        }
    }

    private typealias StoreCopy = StoreCompression.Copy

    private func damageTemporary(beside target: String) throws {
        let folder = (target as NSString).deletingLastPathComponent
        guard let name = try FileManager.default.contentsOfDirectory(atPath: folder).first(where: { $0.hasPrefix(".mb4d-") }) else {
            throw TestFailure.failed("no temporary file to damage")
        }
        let fork = open(folder + "/" + name + "/..namedfork/rsrc", O_WRONLY)
        defer { close(fork) }
        let garbage = [UInt8](noise(4_096))
        try expectEqual(pwrite(fork, garbage, garbage.count, 200_000), garbage.count, "damage written")
    }

    /// Edits, even one that keeps size and date, and truncation: the mixed copy is thrown away.
    func test_sourceChangedMeanwhileFallsBack() throws {
        let edits: [(String, @Sendable (String) throws -> Void)] = [
            ("same size and date", { path in
                var before = stat()
                lstat(path, &before)
                let file = open(path, O_WRONLY)
                pwrite(file, "EDITED", 6, 10)
                close(file)
                var times = [before.st_atimespec, before.st_mtimespec]
                utimensat(AT_FDCWD, path, &times, 0)
            }),
            ("truncated", { truncate($0, 70_000) }),
            ("grown", { path in
                let file = open(path, O_WRONLY | O_APPEND)
                write(file, "more", 4)
                close(file)
            }),
        ]
        for (label, edit) in edits {
            let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
            let names = try makeFiles(box.home)
            let result = try run(compressedConfig(box), box) { source, target in
                try FileCompression.copy(from: source, to: target) { if $0 == 1, source.hasSuffix("/large.txt") { try edit(source) } }
            }
            try expect(result.manifest.complete, "\(label): complete: \(result.manifest.incompleteReasons)")
            try expectEqual(result.manifest.compression?.failures, 1, "\(label): only the changed file")
            try expectEqual(result.manifest.compression?.files, 5, "\(label): the others are compressed")
            let saved = result.snapshot.path + "/data/large.txt"
            try expect(!(try isCompressed(saved)), "\(label): the usual copy")
            try expectEqual(try hash(saved), try hash(box.home + "/data/large.txt"), "\(label): of the current contents")
            try expectEqual(try FileManager.default.contentsOfDirectory(atPath: result.snapshot.path + "/data").count, names.count,
                            "\(label): no temporary left")
        }
    }

    /// Field by field against `copyfile` with COPYFILE_ALL; what differs is only the compression.
    func test_sameAttributesAsTheUsualCopy() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let source = box.root.appendingPathComponent("a.txt").path
        let folder = box.root.appendingPathComponent("copies").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        // Entries the destination folder hands down must end up the same too.
        try expect(Shell.run("/bin/chmod", ["+a", "everyone allow read,file_inherit", folder]).ok, "inherited entry")
        let variants: [(String, mode_t, UInt32, [[String]])] = [
            ("ordinary", 0o644, 0, []),
            ("read-only with attributes and ACL", 0o440, UInt32(UF_HIDDEN | UF_NODUMP), [
                ["/usr/bin/xattr", "-w", "com.example.note", "kept"],
                ["/usr/bin/xattr", "-w", "com.apple.metadata:com_apple_backup_excludeItem", "x"],
                ["/usr/bin/xattr", "-w", "com.apple.quarantine", "0081;00000000;Safari;"],
                ["/bin/chmod", "+a", "everyone deny delete"],
            ]),
            ("set-user-id and followed by its program", 0o6755, UInt32(UF_TRACKED), []),
        ]
        for (label, mode, flags, commands) in variants {
            try text(300_000).write(to: URL(fileURLWithPath: source))
            for command in commands { try expect(Shell.run(command[0], Array(command.dropFirst()) + [source]).ok, "\(command)") }
            try expectEqual(chmod(source, mode), 0, "fixture mode")
            var times = [timespec(tv_sec: 1_600_000_000, tv_nsec: 5), timespec(tv_sec: 1_700_000_000, tv_nsec: 123_456_789)]
            try expectEqual(utimensat(AT_FDCWD, source, &times, 0), 0, "fixture date")
            try expectEqual(chflags(source, flags), 0, "fixture flags")
            try HardLinker.copyFile(from: source, to: folder + "/usual")
            // Reading the source moved its access date.
            try expectEqual(utimensat(AT_FDCWD, source, &times, 0), 0, "fixture date")
            let before = try info(source), started = time(nil)
            try expect(try copies(from: source, to: folder + "/compressed"), "\(label): compressed")
            let usual = try info(folder + "/usual"), mine = try info(folder + "/compressed"), after = try info(source)
            func seconds(_ t: timespec) -> String { "\(t.tv_sec).\(t.tv_nsec)" }
            func fields(_ s: stat) -> [String] {
                ["size \(s.st_size)", "mode \(s.st_mode)", "owner \(s.st_uid):\(s.st_gid)", "flags \(s.st_flags & ~UInt32(UF_COMPRESSED))",
                 "links \(s.st_nlink)", "modified \(seconds(s.st_mtimespec))", "created \(seconds(s.st_birthtimespec))"]
            }
            try expectEqual(fields(mine), fields(usual), label)
            // An antivirus may read any new file at once, which moves its access date to now.
            try expect(mine.st_atimespec.tv_sec == before.st_atimespec.tv_sec || mine.st_atimespec.tv_sec >= started,
                       "\(label): access date \(seconds(mine.st_atimespec))")
            try expectEqual(try attributes(folder + "/compressed"), try attributes(folder + "/usual"), "\(label): attributes")
            try expectEqual(accessList(folder + "/compressed"), accessList(folder + "/usual"), "\(label): ACL")
            try expect(accessList(folder + "/usual") != nil, "\(label): there is an ACL to compare")
            try expectEqual(try hash(folder + "/compressed"), try hash(folder + "/usual"), "\(label): contents")
            try expectEqual([after.st_ctimespec.tv_sec, after.st_ctimespec.tv_nsec], [before.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec],
                            "\(label): the source is not touched")
            for path in [source, folder + "/usual", folder + "/compressed"] {
                chflags(path, 0)
                _ = Shell.run("/bin/chmod", ["-N", path])
                try FileManager.default.removeItem(atPath: path)
            }
        }
    }

    private func attributes(_ path: String) throws -> [String: Data] {
        let length = listxattr(path, nil, 0, 0)
        guard length > 0 else { return [:] }
        var names = [CChar](repeating: 0, count: length)
        listxattr(path, &names, length, 0)
        var result: [String: Data] = [:]
        for part in names.split(separator: 0) {
            let name = String(decoding: part.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            var value = Data(count: max(0, getxattr(path, name, nil, 0, 0, 0)))
            let count = value.count
            _ = value.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, count, 0, 0) }
            result[name] = value
        }
        return result
    }

    private func accessList(_ path: String) -> String? {
        guard let list = acl_get_file(path, ACL_TYPE_EXTENDED) else { return nil }
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        guard let text = acl_to_text(list, nil) else { return nil }
        defer { acl_free(text) }
        return String(cString: text)
    }

    func test_whatIsLeftToTheUsualCopy() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let path = box.root.appendingPathComponent("a.txt").path, target = box.root.appendingPathComponent("copy.txt").path
        try text(100_000).write(to: URL(fileURLWithPath: path))
        try expectEqual(symlink(path, path + ".link"), 0, "fixture link")
        chflags(path, UInt32(UF_IMMUTABLE))
        let locked = try FileCompression.copy(from: path, to: target)
        chflags(path, 0)
        try expectNil(locked, "a locked file")
        try expect(!(try copies(from: path + ".link", to: target)), "a link is never followed")
        try expect(!(try copies(from: path + ".missing", to: target)), "a file that is gone")
        try expect(!FileManager.default.fileExists(atPath: target), "nothing written")

        // Hard links of the source are ordinary files; an existing destination is never replaced.
        try HardLinker.hardLink(from: path, to: path + ".second")
        try expect(try copies(from: path, to: target), "a file with two names")
        let existing = try info(target).st_ino
        do { _ = try FileCompression.copy(from: path, to: target); try fail("an existing destination must refuse") }
        catch let error as NSError where error.domain == NSPOSIXErrorDomain {}
        try expectEqual(try info(target).st_ino, existing, "still the first copy")

        // A source already compressed keeps its compression through the usual copy.
        try expect(!(try copies(from: target, to: path + ".again")), "an already compressed file")
        try HardLinker.copyFile(from: target, to: path + ".again")
        try expect(try isCompressed(path + ".again"), "stays compressed")
        try expectEqual(try hash(path + ".again"), try hash(path), "with the same contents")
        let left = try FileManager.default.contentsOfDirectory(atPath: box.root.path).filter { $0.hasPrefix(".mb4d-") }
        try expectEqual(left, [], "no temporary left")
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
        let compression = StoreCompression { _, _ in throw TestFailure.failed("must not run") }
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
        // Forced: Microsoft Defender's DLP agent can hold a new volume for minutes.
        try expect(EncryptedStore.close(store, force: true), "closes")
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
