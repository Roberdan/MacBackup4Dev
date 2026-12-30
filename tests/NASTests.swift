import Foundation

/// Backups on a NAS (4.4). No NAS is needed: the network boundary is replaced, and the move
/// between two places uses real encrypted images in temporary folders.
final class NASTests {
    let safety = SafetyTests()

    func test_shareAddressesAreUnderstoodInEveryForm() throws {
        let share = try unwrap(NetworkShare(url: "smb://roberto@UNAS-Pro.local/MacBackup"), "plain address")
        try expectEqual(share.host, "UNAS-Pro.local", "host")
        try expectEqual(share.share, "MacBackup", "share")
        try expectEqual(share.user, "roberto", "user")
        try expectEqual(NetworkShare(url: share.url), share, "saved address reads back the same")
        try expectEqual(share.label, "MacBackup su UNAS-Pro", "label without .local")

        let bonjour = NetworkShare(host: "Franci MacBook Pro14._smb._tcp.local", share: "Backup Mac", user: "")
        try expect(!bonjour.url.contains(" "), "spaces are encoded: \(bonjour.url)")
        try expectEqual(NetworkShare(url: bonjour.url), bonjour, "a Bonjour name with spaces survives the round trip")

        let mounted = try unwrap(NetworkShare(mountedFrom: "//WORKGROUP;roberto@unas-pro._smb._tcp.local/MacBackup"),
                                 "statfs form with domain")
        try expectEqual(mounted.user, "roberto", "domain dropped from the user")
        try expect(mounted.sameShare(as: share), "same share whatever the spelling of the host")
        try expect(!mounted.sameShare(as: NetworkShare(host: "UNAS-Pro.local", share: "Altro", user: "roberto")),
                   "another folder of the same NAS is another share")
        try expectNil(NetworkShare(url: "smb://host/a/b"), "a sub-folder is not a share")
        try expectNil(NetworkShare(url: "afp://host/share"), "only SMB")
        try expectEqual(NetworkShare(mountedFrom: "//host/Percent%20Share")?.share, "Percent Share", "percent-decoded")
    }

    func test_nasIsConnectedOnlyWhenItAnswers() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let original = NAS.boundary
        defer { NAS.boundary = original }
        let share = NetworkShare(host: "unas.local", share: "MacBackup", user: "roberto")
        let point = box.root.appendingPathComponent("Volumes/MacBackup")
        final class Calls { var mounts = 0; var unmounts = 0; var mounted: [(share: NetworkShare, mountPoint: URL)] = [] }
        let calls = Calls()
        var reachable = false
        NAS.boundary = NASBoundary(mounted: { calls.mounted }, reachable: { _, _ in reachable },
                                   mountSilently: { s, _ in calls.mounts += 1; calls.mounted = [(s, point)]; return point },
                                   mountWithLogin: { _, _ in throw NAS.Failure.mountFailed("test", "no window in tests") },
                                   unmount: { _ in calls.unmounts += 1; calls.mounted = []; return true })

        do { try NAS.ensureMounted(share, expected: point); try fail("away from home must not mount") }
        catch let failure as NAS.Failure { try expect(failure.isUnreachable, "unreachable, not a failure: \(failure)") }
        try expectEqual(calls.mounts, 0, "no mount attempt (NetFS would wait a minute)")

        reachable = true
        try expect(try NAS.ensureMounted(share, expected: point), "mounted by this call")
        try expect(NAS.mountedByApp(share), "remembered as connected by the app")
        try expect(!(try NAS.ensureMounted(share, expected: point)), "already there: nothing to do")
        try expectEqual(calls.mounts, 1, "mounted once")

        let config = storeConfig(share: share, folder: point)
        NAS.release(config)
        try expectEqual(calls.unmounts, 1, "the app's own connection is released after use")
        try expect(!NAS.mountedByApp(share), "and forgotten")

        // Connected by the user in the Finder: never disconnected by the app.
        calls.mounted = [(share, point)]
        NAS.release(config)
        try expectEqual(calls.unmounts, 1, "a share the user connected stays connected")

        calls.mounted = []
        let elsewhere = box.root.appendingPathComponent("Volumes/MacBackup-1")
        NAS.boundary.mountSilently = { s, _ in calls.mounted = [(s, elsewhere)]; return elsewhere }
        do { try NAS.ensureMounted(share, expected: point); try fail("a different mount point must be refused") }
        catch let failure as NAS.Failure {
            try expectEqual(failure, .wrongMountPoint(point.path, elsewhere.path), "says where it went")
        }
        try expectEqual(calls.unmounts, 2, "the unexpected mount is undone")
    }

    /// Scar 2026-12-29: the configuration kept the Bonjour name (`UNAS-Pro._smb._tcp.local`)
    /// while the mount table said `192.168.1.20`. The app did not recognise its own folder, NetFS
    /// answered "File exists" and every backup failed with a message about the password.
    func test_shareMountedByItsAddressIsStillTheShare() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let original = NAS.boundary, originalAsk = NAS.mayAskForLogin
        defer { NAS.boundary = original; NAS.mayAskForLogin = originalAsk; NAS.clearMountedByApp() }
        let share = try unwrap(NetworkShare(url: "smb://roberto@UNAS-Pro._smb._tcp.local/MacBackup"), "saved address")
        let byAddress = try unwrap(NetworkShare(mountedFrom: "//WORKGROUP;roberto@192.168.1.20/MacBackup"),
                                   "mount table form")
        let point = box.root.appendingPathComponent("Volumes/MacBackup")
        final class Calls { var mounts = 0; var logins = 0; var unmounts = 0; var mounted: [(share: NetworkShare, mountPoint: URL)] = [] }
        let calls = Calls()
        NAS.boundary = NASBoundary(mounted: { calls.mounted }, reachable: { _, _ in true },
                                   mountSilently: { _, _ in calls.mounts += 1; throw NAS.Failure.alreadyConnected("test") },
                                   mountWithLogin: { _, _ in calls.logins += 1; throw NAS.Failure.loginCancelled("test") },
                                   unmount: { _ in calls.unmounts += 1; return true })

        calls.mounted = [(byAddress, point)]
        try expect(!(try NAS.ensureMounted(share, expected: point)), "already connected by its address: nothing to do")
        try expectEqual(calls.mounts, 0, "no new connection attempt")

        // The marker written when the app connected it by the Bonjour name: since then the
        // folder was connected again by its address (the Finder): it is the user's now.
        NAS.markMountedByApp(share)
        try expect(!NAS.mountedByApp(share, expected: point), "a folder connected again by another address is not the app's")
        let config = storeConfig(share: share, folder: point)
        NAS.release(config)
        try expectEqual(calls.unmounts, 0, "never disconnected under the user")
        NAS.markMountedByApp(byAddress)
        try expect(NAS.mountedByApp(share, expected: point), "the app's own connection, recorded as the mount table shows it")

        // Another folder at the expected place is not the share.
        calls.mounted = [(NetworkShare(host: "192.168.1.20", share: "Altro", user: "roberto"), point)]
        try expectNil(NAS.mountPoint(of: share, expected: point), "the folder name must match")
        // Elsewhere the address must match too.
        calls.mounted = [(byAddress, box.root.appendingPathComponent("Volumes/Other"))]
        try expectNil(NAS.mountPoint(of: share, expected: point), "an address match is needed away from the expected place")

        // macOS says "File exists" and the folder shows up by its address: found, not an error.
        calls.mounted = []
        NAS.boundary.mountSilently = { _, _ in calls.mounts += 1; calls.mounted = [(byAddress, point)]; throw NAS.Failure.alreadyConnected("x") }
        try expect(!(try NAS.ensureMounted(share, expected: point)), "found after File exists")
        calls.mounted = []
        NAS.boundary.mountSilently = { _, _ in throw NAS.Failure.alreadyConnected("x") }
        do { try NAS.ensureMounted(share, expected: point); try fail("File exists with nothing to find must fail") }
        catch let failure as NAS.Failure { try expectEqual(failure, .alreadyConnected(share.label), "says it is connected elsewhere") }
    }

    /// He asked (2026-12-29): connecting the NAS asks for user name and password. A backup from the
    /// menu app opens macOS's login window when the connection without a window fails; the
    /// scheduled backup cannot, and says how to fix it instead of blaming a password.
    func test_nasAsksForLoginOnlyWhereAWindowCanAppear() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let original = NAS.boundary, originalAsk = NAS.mayAskForLogin
        defer { NAS.boundary = original; NAS.mayAskForLogin = originalAsk; NAS.clearMountedByApp() }
        let share = NetworkShare(host: "UNAS-Pro._smb._tcp.local", share: "MacBackup", user: "roberto")
        let point = box.root.appendingPathComponent("Volumes/MacBackup")
        final class Calls { var logins = 0; var mounted: [(share: NetworkShare, mountPoint: URL)] = [] }
        let calls = Calls()
        NAS.boundary = NASBoundary(mounted: { calls.mounted }, reachable: { _, _ in true },
                                   mountSilently: { _, _ in throw NAS.Failure.mountFailed("x", "Authentication error, codice 80") },
                                   mountWithLogin: { s, _ in calls.logins += 1; calls.mounted = [(s, point)]; return point },
                                   unmount: { _ in true })

        NAS.mayAskForLogin = false
        do { try NAS.ensureMounted(share, expected: point); try fail("no window in the scheduled backup") }
        catch let failure as NAS.Failure {
            try expectEqual(failure, .loginNeeded(share.label, "Authentication error, codice 80"), "says a login is needed")
            try expect(failure.localizedDescription.contains("menu"), "says where to type it: \(failure.localizedDescription)")
        }
        try expectEqual(calls.logins, 0, "no window outside the menu app")

        NAS.mayAskForLogin = true
        try expect(try NAS.ensureMounted(share, expected: point), "connected through the login window")
        try expectEqual(calls.logins, 1, "asked once")
        try expect(NAS.mountedByApp(share, expected: point), "the app's connection, released after the backup")

        calls.mounted = []
        NAS.boundary.mountWithLogin = { _, _ in throw NAS.Failure.loginCancelled(share.label) }
        do { try NAS.ensureMounted(share, expected: point); try fail("a cancelled login must not pass") }
        catch let failure as NAS.Failure { try expectEqual(failure, .loginCancelled(share.label), "cancelled is said plainly") }
    }

    /// Scar 2026-12-30: a backup in the menu app failed while the NAS was gone and could not
    /// delete its marker; once the store came back, the marker named the live app and every
    /// backup for a day stopped at "C'è già un backup in corso".
    func test_ownLeftoverLockDoesNotBlockTheNextBackup() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let me = ProcessInfo.processInfo.processIdentifier
        let path = box.root.appendingPathComponent("rustymacbackup.lock").path
        try "\(me)\n2026-12-29T20:24:04Z\nOLD-SESSION".write(toFile: path, atomically: true, encoding: .utf8)
        try expect(!BackupLockFile.holderIsLive(atPath: path), "a run of this process that ended is not live")
        let session = try BackupEngine.acquireLock(at: path)
        try expect(BackupLockFile.holderIsLive(atPath: path), "the run going on now is live")
        do { try BackupEngine.acquireLock(at: path); try fail("a second run must wait") }
        catch BackupError.lockExists {}
        BackupEngine.releaseLock(at: path, session: session)
        try expect(!FileManager.default.fileExists(atPath: path), "released")
        try expect(BackupLockFile.holderIsLive("\(me + 1)\nx\ny", processAlive: { _ in true }), "another live process holds it")
        try expect(!BackupLockFile.holderIsLive("\(me + 1)\nx\ny", processAlive: { _ in false }), "a dead process does not")
        try expect(!BackupLockFile.holderIsLive("\(me)"), "an old marker with only our PID is stale")
    }

    func test_destinationCanBeChangedOnlyWhenNothingElseWrites() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let state = AppUIState()
        try expect(!state.canChangeDestination, "no configuration yet")
        state.config = safety.config(box, sources: ["data"])
        for idle in [AppState.idle, .stale, .diskAbsent, .error] {
            state.appState = idle
            try expect(state.canChangeDestination, "can change while \(idle)")
        }
        for busy in [AppState.running, .restoring, .stopping] {
            state.appState = busy
            try expect(!state.canChangeDestination, "cannot change while \(busy)")
        }
        state.appState = .idle
        state.cleanupPhase = .deleting
        try expect(!state.canChangeDestination, "not during a cleanup")
    }

    func test_configKeepsTheShare() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        var cfg = safety.config(box, sources: ["data"])
        cfg.encryption = EncryptionConfig(container: "/Volumes/MacBackup/MacBackup4Dev.sparsebundle",
                                          volume: "MacBackup4Dev-ab12cd", share: "smb://roberto@unas.local/MacBackup")
        let url = box.root.appendingPathComponent("c.toml")
        try cfg.save(to: url)
        let back = try Config.load(from: url)
        try expectEqual(back.encryption, cfg.encryption, "share saved and read back")
        try expectEqual(back.encryption.networkShare?.share, "MacBackup", "parsed")
        try expectEqual(back.diskURL.path, "/Volumes/MacBackup", "the share plays the backup disk")
    }

    /// The NAS is disconnected between backups: the menu still knows "protected since when",
    /// and it still ages (two days later it is no longer "protected").
    /// 2026-12-10: the midnight run failed during a two-minute night wake; the next try was a day
    /// later. A backup is overdue after one interval plus 2 hours, and caught up then.
    func test_overdueBackupIsCaughtUp() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try expect(!AppDelegate.backupIsOverdue(lastComplete: now.addingTimeInterval(-25 * 3600), intervalMinutes: nil, now: now),
                   "a day and one hour is still within the daily schedule's margin")
        try expect(AppDelegate.backupIsOverdue(lastComplete: now.addingTimeInterval(-27 * 3600), intervalMinutes: nil, now: now),
                   "a missed nightly backup is overdue the next morning")
        try expect(AppDelegate.backupIsOverdue(lastComplete: now.addingTimeInterval(-4 * 3600), intervalMinutes: 60, now: now),
                   "hourly schedules use their own interval")
        try expect(AppDelegate.backupIsOverdue(lastComplete: nil, intervalMinutes: nil, now: now), "never backed up is overdue")
    }

    /// 2026-12-10: a stat on the store waited while macOS checked it and froze the menu app.
    func test_storeProbeNeverHoldsTheCaller() throws {
        let gate = DispatchSemaphore(value: 0)
        let probe = StoreProbe(check: { _ in gate.wait(); return true })
        let started = Date()
        try expectEqual(probe.answer("/Volumes/x", patience: 0.2), .busy, "a volume that does not answer is busy")
        try expectEqual(probe.answer("/Volumes/x", patience: 5), .busy, "no second stat while one is pending")
        try expect(Date().timeIntervalSince(started) < 2, "the caller is never held")
        gate.signal()
        Thread.sleep(forTimeInterval: 0.2)
        try expectEqual(StoreProbe(check: { _ in true }).answer("/x"), .present, "an answering volume is present")
        try expectEqual(StoreProbe(check: { _ in false }).answer("/x"), .absent, "a missing folder is absent")
        try expectEqual(StoreProbe().answer(FileManager.default.temporaryDirectory.path), .present, "real stat works")
    }

    func test_summaryWithoutTheNASStillAges() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let dest = URL(fileURLWithPath: box.dest)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd_HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
        let now = Date()
        try safety.makeSnapshot(dest, f.string(from: now.addingTimeInterval(-3600)), complete: true)
        let cache = box.root.appendingPathComponent("protection.json").path
        ProtectionSummary.saveCache(ProtectionSummary.briefs(destination: dest), now: now, path: cache)
        let cached = try unwrap(ProtectionSummary.cachedBriefs(path: cache), "cache read back")
        try expectEqual(ProtectionSummary.build(briefs: cached, now: now).level, .protected, "fresh: protected")
        try expectEqual(ProtectionSummary.build(briefs: cached, now: now).headline,
                        ProtectionSummary.build(destination: dest, now: now).headline, "same words as from the disk")
        try expectEqual(ProtectionSummary.build(briefs: cached, now: now.addingTimeInterval(2 * 86_400)).level, .attention,
                        "two days without the NAS: attention")
    }

    /// The whole history moves with the image: same snapshots, same password, old disk intact,
    /// and no backup may start meanwhile.
    func test_historyMovesToTheNewPlaceAndTheOldOneIsUntouched() throws {
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let oldDisk = box.root.appendingPathComponent("old-disk")
        let nas = box.root.appendingPathComponent("nas-share")
        try FileManager.default.createDirectory(at: oldDisk, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nas, withIntermediateDirectories: true)
        let id = String(UUID().uuidString.prefix(6)).lowercased()
        let current = EncryptedStore.Setup(container: oldDisk.appendingPathComponent(EncryptedStore.imageName).path,
                                           volume: "MB4DMove-\(id)")
        let password = "una frase lunga"
        defer { EncryptedStore.close(current, force: true) }
        try EncryptedStore.create(current, password: password, sizeBytes: 2 * 1_073_741_824)
        try EncryptedStore.writeVolumeMarker(current)
        try EncryptedStore.open(current, password: password)
        let dest = URL(fileURLWithPath: current.destination)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        try safety.makeSnapshot(dest, "2026-11-28_000000", complete: true)
        try safety.makeSnapshot(dest, "2026-11-29_000000", complete: true)
        let oldBands = try FileManager.default.contentsOfDirectory(atPath: current.container + "/bands").sorted()

        var cfg = safety.config(box, sources: ["data"])
        cfg.encryption = EncryptionConfig(container: current.container, volume: current.volume)
        cfg.destination.path = current.destination
        let inspection = DestinationMove.inspect(folder: nas, current: cfg)
        try expectEqual(inspection.choices, [.copyHistory, .startFresh], "an empty place offers copy or fresh start")
        try expect(inspection.historyBytes > 0, "history size measured")

        final class Seen: @unchecked Sendable { var movingDuringCopy = false; var progress = 0; var reopenRefused = false }
        let seen = Seen()
        let share = NetworkShare(host: "unas.local", share: "nas-share", user: "roberto")

        // A copy that cannot be verified (here: wrong password) goes back to "unfinished":
        // never left under the final name, never offered as a backup to adopt (review 4.4).
        do {
            _ = try DestinationMove.apply(.copyHistory, folder: nas, share: share, config: cfg, password: "password sbagliata")
            try fail("an unverified copy must not be switched to")
        } catch is DestinationMove.MoveError {}
        try expect(!FileManager.default.fileExists(atPath: DestinationMove.container(in: nas).path), "no image under the final name")
        try expect(FileManager.default.fileExists(atPath: DestinationMove.partial(in: nas).path), "kept as unfinished copy")
        let retry = DestinationMove.inspect(folder: nas, current: cfg)
        try expect(retry.partialCopy && retry.existingVolume == nil, "offered as a copy to resume, not as a backup")

        let moved = try DestinationMove.apply(.copyHistory, folder: nas, share: share, config: cfg, password: password,
                                              progress: { _, _ in
                                                  seen.progress += 1
                                                  if DestinationMove.isMoving { seen.movingDuringCopy = true }
                                                  // The app polls and would reopen the original being copied.
                                                  do { try EncryptedStore.ensureOpen(cfg) }
                                                  catch DestinationMove.MoveError.moving { seen.reopenRefused = true }
                                                  catch {}
                                              })
        let copied = EncryptedStore.Setup(container: moved.encryption.container, volume: moved.encryption.volume)
        defer { EncryptedStore.close(copied, force: true) }
        try expectEqual(moved.encryption.container, nas.appendingPathComponent(EncryptedStore.imageName).path, "image on the NAS")
        try expectEqual(moved.encryption.share, share.url, "the share is remembered")
        try expectEqual(moved.destination.path, current.destination, "same volume name, same backup folder")
        try expectEqual(moved.source.paths, cfg.source.paths, "sources unchanged")
        try expect(EncryptedStore.isOpen(copied), "the copy is open")
        try expectEqual(SnapshotCatalog.list(at: URL(fileURLWithPath: copied.destination)).map(\.name),
                        ["2026-11-29_000000", "2026-11-28_000000"], "every snapshot came along")
        try expect(seen.progress > 0 && seen.movingDuringCopy, "progress reported while backups were held back")
        try expect(seen.reopenRefused, "the original cannot be reopened while it is copied")
        try expect(EncryptedStore.imageDevice(copied) != nil, "the image open is the copy, not the original")
        try expect(!DestinationMove.isMoving, "backups allowed again afterwards")
        try expect(!FileManager.default.fileExists(atPath: DestinationMove.partial(in: nas).path), "no partial copy left")
        try expectEqual(try FileManager.default.contentsOfDirectory(atPath: current.container + "/bands").sorted(), oldBands,
                        "the old disk's image is untouched")

        // Moving onto the image that is already there: it is used, not copied again.
        EncryptedStore.close(copied)
        let again = DestinationMove.inspect(folder: nas, current: cfg)
        try expectEqual(again.choices, [.useExisting], "an existing backup is offered as it is")
        try expectEqual(again.existingVolume, current.volume, "and recognised")
    }

    private func storeConfig(share: NetworkShare, folder: URL) -> Config {
        var cfg = Config(source: SourceConfig(paths: []), destination: DestinationConfig(path: "/Volumes/MB4D-none/MacBackup4Dev"),
                         exclude: ExcludeConfig(patterns: []), retention: RetentionConfig())
        cfg.encryption = EncryptionConfig(container: folder.appendingPathComponent(EncryptedStore.imageName).path,
                                          volume: "MB4D-none-\(UUID().uuidString.prefix(6))", share: share.url)
        return cfg
    }

    private func unwrap<T>(_ value: T?, _ what: String) throws -> T {
        guard let value else { throw TestFailure.failed("missing: \(what)") }
        return value
    }
}
