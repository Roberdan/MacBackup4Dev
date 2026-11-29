import Foundation

/// Moving the backups to another disk or to a NAS (4.4). The backups are one encrypted image:
/// moving them is copying that image, so every snapshot, hard link and the password come along.
/// The old disk is never modified: it stays a complete, readable copy.
enum DestinationMove {
    enum Choice: Equatable {
        /// Copy the current image (all the history) to the new place. Hours for a large one.
        case copyHistory
        /// The new place already holds a MacBackup4Dev image: use it as it is.
        case useExisting
        /// A new, empty image there with the same password; the history stays on the old disk.
        case startFresh
    }

    struct Inspection: Equatable {
        /// Volume name of the image already at the target, if any.
        var existingVolume: String?
        /// Unfinished copy left by an interrupted move (it is resumed, not restarted).
        var partialCopy: Bool
        var historyBytes: UInt64
        var freeBytes: UInt64
        var choices: [Choice]
    }

    enum MoveError: LocalizedError, Equatable {
        case sameFolder
        case notEncrypted
        case noSpace(UInt64, UInt64)
        case inUse
        case busy
        case moving
        case copyFailed(String)
        case verifyFailed(String)
        case nothingThere
        var errorDescription: String? {
            switch self {
            case .sameFolder: return "È già questo il posto dei backup."
            case .notEncrypted: return "Lo spostamento serve un backup cifrato: cifra prima i backup."
            case .noSpace(let need, let free):
                return "Spazio insufficiente: servono \(Fmt.formatBytes(need)), liberi \(Fmt.formatBytes(free))."
            case .inUse: return "Il backup attuale è in uso (un backup o un ripristino): riprova quando ha finito."
            case .busy: return "Sto già spostando i backup."
            case .moving: return "Sto spostando i backup sul nuovo disco: il prossimo backup parte quando ho finito."
            case .copyFailed(let why): return "Copia non riuscita: \(why). Riprova: riparte da dove era arrivata."
            case .verifyFailed(let why): return "La copia non si apre come l'originale (\(why)): resto sul disco di prima."
            case .nothingThere: return "Qui non c'è un backup da usare."
            }
        }
    }

    static func container(in folder: URL) -> URL { folder.appendingPathComponent(EncryptedStore.imageName) }
    static func partial(in folder: URL) -> URL { folder.appendingPathComponent(EncryptedStore.imageName + ".copia-in-corso") }

    /// What can be done at `folder` (a disk's top folder or a NAS shared folder).
    static func inspect(folder: URL, current: Config?) -> Inspection {
        let fm = FileManager.default
        let existing = fm.fileExists(atPath: container(in: folder).path)
            ? EncryptedStore.volumeName(ofContainer: container(in: folder).path) : nil
        let partialCopy = fm.fileExists(atPath: partial(in: folder).path)
        let currentSetup = current?.encryption.setup
        let history = currentSetup.map { fm.fileExists(atPath: $0.container) ? EncryptedStore.allocatedSize($0.container) : 0 } ?? 0
        let free = UInt64((try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0)
        var choices: [Choice] = []
        if existing != nil { choices.append(.useExisting) }
        if existing == nil, currentSetup != nil, history > 0 { choices.append(.copyHistory) }
        if existing == nil { choices.append(.startFresh) }
        return Inspection(existingVolume: existing, partialCopy: partialCopy, historyBytes: history,
                          freeBytes: free, choices: choices)
    }

    /// One move at a time, and never during a backup: backups (this app or the scheduled one)
    /// check `isMoving` before they start.
    static var lockPath: String { EncryptedStore.stateDirectory + "/destination-move.lock" }
    private static var heldLock: Int32 = -1

    static var isMoving: Bool {
        let fd = open(lockPath, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if heldLock >= 0 { return true }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return true
    }

    private static func beginMove() throws {
        try FileManager.default.createDirectory(atPath: (lockPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw MoveError.busy }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw MoveError.busy }
        heldLock = fd
    }

    private static func endMove() {
        guard heldLock >= 0 else { return }
        flock(heldLock, LOCK_UN)
        close(heldLock)
        heldLock = -1
    }

    /// Carries out `choice` and returns the configuration to save: same sources and settings,
    /// the image at `folder`. `share` is the NAS shared folder when `folder` is one.
    /// `password` opens the current image (and the copy); `progress` gets copied/total bytes.
    static func apply(_ choice: Choice, folder: URL, share: NetworkShare?, config: Config, password: String,
                      progress: @escaping (UInt64, UInt64) -> Void = { _, _ in },
                      cancelled: @escaping () -> Bool = { false }) throws -> Config {
        try beginMove()
        defer { endMove() }
        let target = container(in: folder)
        if let setup = config.encryption.setup,
           URL(fileURLWithPath: setup.container).standardized.path == target.standardized.path {
            throw MoveError.sameFolder
        }
        var updated = config
        let setup: EncryptedStore.Setup
        switch choice {
        case .startFresh:
            setup = try EncryptedStore.createStore(on: folder, password: password)
        case .useExisting:
            guard let volume = EncryptedStore.volumeName(ofContainer: target.path) else { throw MoveError.nothingThere }
            let found = EncryptedStore.Setup(container: target.path, volume: volume)
            // A copy of the current image has its volume name: close the current one first.
            if let current = config.encryption.setup, current.volume == volume, EncryptedStore.isOpen(current) {
                guard closeForMove(current) else { throw MoveError.inUse }
            }
            setup = try EncryptedStore.adopt(container: found.container, volume: found.volume, password: password)
        case .copyHistory:
            guard let current = config.encryption.setup else { throw MoveError.notEncrypted }
            // Compaction detaches, rewrites and reopens the image: never copy it meanwhile.
            guard !EncryptedStore.compactionRunning else { throw MoveError.inUse }
            setup = try copyHistory(from: current, to: folder, password: password, progress: progress, cancelled: cancelled)
        }
        try FileManager.default.createDirectory(atPath: setup.destination, withIntermediateDirectories: true)
        updated.encryption = EncryptionConfig(container: setup.container, volume: setup.volume, share: share?.url ?? "")
        updated.destination.path = setup.destination
        Log.info("Backups moved (\(choice)) to \(setup.container)\(share.map { " on " + $0.url } ?? "")")
        return updated
    }

    /// Spotlight and Defender keep a just-written volume busy for a few seconds (measured
    /// 2026-10-11): flush and retry before saying it is in use.
    private static func closeForMove(_ setup: EncryptedStore.Setup) -> Bool {
        for attempt in 0..<4 {
            if EncryptedStore.close(setup) { return true }
            _ = Shell.run("/bin/sync", [], timeout: 120)
            Thread.sleep(forTimeInterval: Double(attempt + 1) * 2)
        }
        return EncryptedStore.close(setup)
    }

    private static func copyHistory(from current: EncryptedStore.Setup, to folder: URL, password: String,
                                     progress: @escaping (UInt64, UInt64) -> Void,
                                     cancelled: @escaping () -> Bool) throws -> EncryptedStore.Setup {
        let fm = FileManager.default
        guard fm.fileExists(atPath: current.container) else { throw MoveError.copyFailed("il backup attuale non è collegato") }
        let total = EncryptedStore.allocatedSize(current.container)
        let partial = partial(in: folder)
        let already = fm.fileExists(atPath: partial.path) ? EncryptedStore.allocatedSize(partial.path) : 0
        let free = UInt64((try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0)
        let need = total > already ? total - already : 0
        // Plain folders in tests report no capacity: only a known figure can refuse.
        if free > 0, need + need / 20 > free { throw MoveError.noSpace(need + need / 20, free) }

        // Nothing may write into the image while its files are copied: no backup holds it, and
        // it is closed (an open image keeps changing its bands).
        // The move lock (held since `beginMove`) already keeps new backups out; the destination
        // lock only proves none is running now. It is released before closing: its open file
        // lives inside the image and would make macOS refuse to close it.
        var expected: String?
        if EncryptedStore.isOpen(current) {
            do { _ = try DestinationLock(at: URL(fileURLWithPath: current.destination)) }
            catch { throw MoveError.inUse }
            expected = SnapshotCatalog.latestComplete(at: URL(fileURLWithPath: current.destination))?.name
        }
        guard closeForMove(current) else { throw MoveError.inUse }
        // Read the newest complete snapshot now if it was closed: the copy must show the same one.
        let reference: String?
        if expected == nil {
            try EncryptedStore.open(current, password: password)
            reference = SnapshotCatalog.latestComplete(at: URL(fileURLWithPath: current.destination))?.name
            guard closeForMove(current) else { throw MoveError.inUse }
        } else { reference = expected }

        let done = DispatchSemaphore(value: 0)
        final class Flag: @unchecked Sendable { var finished = false }
        let flag = Flag()
        DispatchQueue.global(qos: .utility).async {
            // Measuring walks every band (about 130,000 for 1 TB), over the network on a NAS: not too often.
            while done.wait(timeout: .now() + 15) == .timedOut, !flag.finished {
                progress(min(EncryptedStore.allocatedSize(partial.path), total), total)
            }
        }
        guard !EncryptedStore.compactionRunning, !EncryptedStore.isOpen(current) else { throw MoveError.inUse }
        // rsync: an interrupted copy resumes with the bands already there.
        let r = Shell.run("/usr/bin/rsync", ["-a", current.container + "/", partial.path + "/"],
                          timeout: 72 * 3600, cancelled: cancelled)
        flag.finished = true
        done.signal()
        guard r.ok else {
            if cancelled() { throw MoveError.copyFailed("interrotta") }
            throw MoveError.copyFailed(String(r.stderr.suffix(200)))
        }
        progress(total, total)
        let target = container(in: folder)
        let copy = EncryptedStore.Setup(container: target.path, volume: current.volume)
        // The copy has the original's volume name, so the same mount point: nothing else may be
        // mounted there, or the check below would read the original (review 4.4, critical).
        if EncryptedStore.isOpen(copy), !closeForMove(current) {
            throw MoveError.verifyFailed("il backup di prima è ancora aperto")
        }
        try? fm.removeItem(atPath: volumeMarker(of: target))
        do {
            try fm.moveItem(at: partial, to: target)
        } catch {
            throw MoveError.copyFailed(error.localizedDescription)
        }
        do {
            try EncryptedStore.open(copy, password: password)
            guard EncryptedStore.imageDevice(copy) != nil else {
                throw MoveError.verifyFailed("non è la copia quella aperta")
            }
            let copied = SnapshotCatalog.latestComplete(at: URL(fileURLWithPath: copy.destination))?.name
            guard copied == reference else {
                throw MoveError.verifyFailed("ultimo backup completo \(copied ?? "nessuno") invece di \(reference ?? "nessuno")")
            }
            // Only a verified copy gets its name marker: without it no one offers it as a backup.
            try EncryptedStore.writeVolumeMarker(copy)
            return copy
        } catch {
            // Back to an unfinished copy, whatever failed: it is resumed, never adopted unchecked.
            try? fm.removeItem(atPath: volumeMarker(of: target))
            // Only a closed copy goes back: one left mounted at the original's mount point would
            // receive the next backups instead of the original (review 4.4). Nothing was written
            // into it, so forcing the close of this read-only check is safe.
            if EncryptedStore.imageDevice(copy) != nil, !closeForMove(copy), !EncryptedStore.close(copy, force: true) {
                Log.error("Move: the unverified copy \(target.path) is still open")
                throw MoveError.inUse
            }
            try? fm.moveItem(at: target, to: partial)
            if let failure = error as? MoveError { throw failure }
            throw MoveError.verifyFailed(error.localizedDescription)
        }
    }

    private static func volumeMarker(of container: URL) -> String {
        container.deletingPathExtension().path + ".volume"
    }
}
