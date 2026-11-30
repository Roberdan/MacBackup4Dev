import Foundation

/// "Libera spazio" as a job that survives (4.5): deleting old snapshots of millions of files
/// takes hours (17 minutes each on a USB disk, 2026-11-30), so it can be paused, goes on after
/// a restart or when the disk comes back, steps aside while a backup runs, and says how much
/// is left. Its state lives on this Mac (`statePath`); one snapshot at a time is renamed
/// `.deleting-*` (never restorable again) and removed in parallel.
enum CleanupJob {
    struct State: Codable, Equatable {
        /// The backup folder the job belongs to (a different disk is never touched).
        var destination: String
        var cutoff: Date
        /// Oldest first.
        var pending: [String]
        var done: [String] = []
        /// Renamed `.deleting-*` and being removed: no longer a backup, not yet gone.
        var current: String?
        /// Files in the planned snapshots (from their manifests) and removed so far.
        var totalFiles: Int64
        var removedFiles: Int64 = 0
        var pausedByUser = false
        var startedAt: Date
        /// Seconds spent removing, for the estimate (pauses and waits do not count).
        var activeSeconds: Double = 0
        var freeAtStart: UInt64

        var count: Int { pending.count + done.count + (current == nil ? 0 : 1) }
        var fraction: Double {
            if totalFiles > 0 { return min(1, Double(removedFiles) / Double(totalFiles)) }
            return count > 0 ? Double(done.count) / Double(count) : 0
        }
        /// Seconds still needed at the speed measured so far; nil before a reliable figure.
        var remainingSeconds: Double? {
            guard activeSeconds > 60, removedFiles > 0, totalFiles > removedFiles else { return nil }
            return Double(totalFiles - removedFiles) / (Double(removedFiles) / activeSeconds)
        }
    }

    enum Stop: Error, Equatable {
        /// Paused, cancelled or a backup started: the job goes on later.
        case interrupted
        /// The backup disk is not there: the job goes on when it comes back.
        case diskAbsent
        /// A backup holds the destination.
        case busy
    }

    static var statePath: String { EncryptedStore.stateDirectory + "/cleanup-job.json" }
    static var lockPath: String { EncryptedStore.stateDirectory + "/cleanup-job.lock" }

    static func load() -> State? {
        guard let data = FileManager.default.contents(atPath: statePath) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }

    static func save(_ state: State) {
        try? FileManager.default.createDirectory(atPath: EncryptedStore.stateDirectory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: URL(fileURLWithPath: statePath), options: .atomic)
    }

    static func clear() { try? FileManager.default.removeItem(atPath: statePath) }

    /// Plans the deletion of `names` (already shown to and confirmed by the user).
    static func plan(destination: URL, cutoff: Date, names: [String], now: Date = Date()) -> State {
        let backups = (try? RetentionManager.readBackups(at: destination)) ?? []
        let chosen = backups.filter { names.contains($0.name) }.sorted { $0.timestamp < $1.timestamp }
        let files = chosen.reduce(Int64(0)) { sum, backup in sum + (SnapshotManifest.read(from: backup.url)?.filesDiscovered ?? 0) }
        return State(destination: destination.path, cutoff: cutoff, pending: chosen.map(\.name), totalFiles: files,
                     startedAt: now, freeAtStart: BackupEngine.diskFreeSpace(at: destination.path))
    }

    /// A new plan joins a saved one for the same backups (what was removed stays counted).
    static func merge(_ new: State, into earlier: State?) -> State {
        guard let earlier, earlier.destination == new.destination else { return new }
        var merged = earlier
        merged.pending = earlier.pending + new.pending.filter { !earlier.pending.contains($0) && !earlier.done.contains($0) && $0 != earlier.current }
        merged.totalFiles = earlier.totalFiles + new.totalFiles
        merged.cutoff = max(earlier.cutoff, new.cutoff)
        merged.pausedByUser = false
        return merged
    }

    /// Held while the job removes: the backup's own leftover cleanup leaves `.deleting-*` alone.
    static var isRunning: Bool {
        let fd = open(lockPath, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return true
    }

    /// Runs until done or stopped; saves the state after every step. Throws `Stop` when it must
    /// go on later, anything else is a real failure (the state is kept for a retry).
    static func run(_ start: State, isCancelled: @escaping () -> Bool,
                    progress: @escaping (State) -> Void = { _ in }) throws -> State {
        try FileManager.default.createDirectory(atPath: EncryptedStore.stateDirectory, withIntermediateDirectories: true)
        let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if fd >= 0 { close(fd) }
            throw Stop.busy
        }
        defer { flock(fd, LOCK_UN); close(fd) }

        let destination = URL(fileURLWithPath: start.destination)
        var state = start
        guard BackupEngine.isVolumeReallyMounted(destination.path),
              FileManager.default.fileExists(atPath: destination.path) else { throw Stop.diskAbsent }

        // Never progress-report more than twice a second (the menu redraws on each).
        final class Clock: @unchecked Sendable { var last = Date.distantPast; let lock = NSLock() }
        let clock = Clock()
        func removing(_ url: URL) throws -> Bool {
            let base = state.removedFiles
            let began = Date()
            let lock = NSLock()
            final class Box: @unchecked Sendable { var removed: Int64 = 0 }
            let box = Box()
            defer {
                state.removedFiles = base + lock.withLock { box.removed }
                state.activeSeconds += Date().timeIntervalSince(began)
                save(state)
            }
            return try SnapshotRemoval.remove(url, isCancelled: isCancelled, onRemoved: { removed in
                lock.withLock { box.removed = removed }
                let now = Date()
                let due = clock.lock.withLock { () -> Bool in
                    guard now.timeIntervalSince(clock.last) > 0.5 else { return false }
                    clock.last = now
                    return true
                }
                if due {
                    var shown = state
                    shown.removedFiles = base + removed
                    shown.activeSeconds += now.timeIntervalSince(began)
                    progress(shown)
                }
            })
        }

        // First what an earlier run left half-removed: it is no longer a backup.
        let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: destination.path)) ?? [])
            .filter { $0.hasPrefix(".deleting-") }.sorted()
        for name in leftovers {
            guard try removing(destination.appendingPathComponent(name)) else { throw Stop.interrupted }
        }
        if let current = state.current {
            state.done.append(current)
            state.current = nil
            save(state)
            Log.info("Pruned: \(current)")
        }

        while let name = state.pending.first {
            if isCancelled() { throw Stop.interrupted }
            guard BackupEngine.isVolumeReallyMounted(destination.path) else { throw Stop.diskAbsent }
            // Rename under the destination lock, with the same checks as the preview: never the
            // newest snapshot, never a protected one (the 3 newest complete, referenced apps).
            let staged: URL
            do {
                let lock = try DestinationLock(at: destination)
                defer { withExtendedLifetime(lock) {} }
                let backups = try RetentionManager.readBackups(at: destination)
                let protected = RetentionManager.protectedNames(backups, fillWithUnverified: false)
                guard let backup = backups.dropFirst().first(where: { $0.name == name }),
                      backup.timestamp < state.cutoff, !protected.contains(name) else {
                    // Gone already, or no longer eligible: skip it, do not delete it.
                    state.pending.removeFirst()
                    save(state)
                    continue
                }
                staged = destination.appendingPathComponent(".deleting-\(name)-\(UUID().uuidString)")
                try FileManager.default.moveItem(at: backup.url, to: staged)
            } catch BackupError.lockExists {
                throw Stop.busy
            }
            state.pending.removeFirst()
            state.current = name
            save(state)
            Log.info("Cleanup: removing \(name)")
            let finished = try removing(staged)
            EncryptedStore.markSpaceFreed(destination: destination)
            guard finished else { throw Stop.interrupted }
            state.done.append(name)
            state.current = nil
            save(state)
            Log.info("Pruned: \(name)")
            progress(state)
        }
        return state
    }
}
