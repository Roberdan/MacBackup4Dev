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
        /// Files of each planned snapshot (a later plan adds only the new ones to `totalFiles`).
        var fileCounts: [String: Int64]? = nil
        /// Space limit (4.6): stop once the backups use no more than this; nil = delete them all.
        var stopBelowBytes: UInt64? = nil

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
        /// Another cleanup (the app's) is already running.
        case busy
        /// A backup holds the destination.
        case backupRunning
    }

    /// Space the backups use now; tests replace it (tiny fixtures free nothing measurable).
    static var usedSpace: (URL) -> UInt64? = { SpaceBudget.usage(at: $0)?.used }

    static var statePath: String { EncryptedStore.stateDirectory + "/cleanup-job.json" }
    static var lockPath: String { EncryptedStore.stateDirectory + "/cleanup-job.lock" }
    static var planLockPath: String { EncryptedStore.stateDirectory + "/cleanup-job.plan.lock" }

    /// Every read-modify-write of the plan (menu, CLI, the running job) happens under this lock:
    /// a "Annulla il resto" can never be overwritten by the job's own save (review 4.5).
    static func withPlanLock<T>(_ body: () throws -> T) rethrows -> T {
        try? FileManager.default.createDirectory(atPath: EncryptedStore.stateDirectory, withIntermediateDirectories: true)
        let fd = open(planLockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
        return try body()
    }

    /// Changes the saved plan; nil when there is none.
    @discardableResult
    static func update(_ change: (inout State) -> Void) -> State? {
        withPlanLock {
            guard var state = load() else { return nil }
            change(&state)
            save(state)
            return state
        }
    }

    /// Saves a new plan, joined with the saved one for the same backups.
    @discardableResult
    static func add(_ new: State) -> State {
        withPlanLock {
            let merged = merge(new, into: load())
            save(merged)
            return merged
        }
    }

    /// The job's save: what the user changed meanwhile wins, then `change`, then saved.
    private static func commit(_ state: inout State, _ change: (inout State) -> Void = { _ in }) {
        withPlanLock {
            state = sync(state)
            change(&state)
            save(state)
        }
    }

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
        var counts: [String: Int64] = [:]
        for backup in chosen { counts[backup.name] = SnapshotManifest.read(from: backup.url)?.filesDiscovered ?? 0 }
        return State(destination: destination.path, cutoff: cutoff, pending: chosen.map(\.name),
                     totalFiles: counts.values.reduce(0, +), startedAt: now,
                     freeAtStart: BackupEngine.diskFreeSpace(at: destination.path), fileCounts: counts)
    }

    /// A new plan joins a saved one for the same backups (what was removed stays counted).
    static func merge(_ new: State, into earlier: State?) -> State {
        guard let earlier, earlier.destination == new.destination else { return new }
        // A cleanup the user chose replaces one the space limit started (and its stop rule).
        if earlier.stopBelowBytes != nil, new.stopBelowBytes == nil {
            var chosen = earlier
            chosen.pending = new.pending.filter { !earlier.done.contains($0) && $0 != earlier.current }
            chosen.stopBelowBytes = nil
            chosen.fileCounts = new.fileCounts
            chosen.totalFiles = earlier.removedFiles + chosen.pending.reduce(0) { $0 + (new.fileCounts?[$1] ?? 0) }
            chosen.cutoff = new.cutoff
            chosen.pausedByUser = false
            return chosen
        }
        var merged = earlier
        let added = new.pending.filter { !earlier.pending.contains($0) && !earlier.done.contains($0) && $0 != earlier.current }
        merged.pending = earlier.pending + added
        // Only what is really new: the snapshots still pending are already counted (review 4.5).
        if let counts = new.fileCounts {
            merged.totalFiles = earlier.totalFiles + added.reduce(0) { $0 + (counts[$1] ?? 0) }
            merged.fileCounts = (earlier.fileCounts ?? [:]).merging(counts) { old, _ in old }
        } else if !added.isEmpty {
            merged.totalFiles = earlier.totalFiles + new.totalFiles
        }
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

    /// The saved plan is the truth for what the user controls (pause, what is left, a plan added
    /// meanwhile); the running job owns what it did. Read before every step and every save, so
    /// "Pausa" and "Annulla il resto" from the menu are never overwritten (review 4.5).
    static func sync(_ state: State) -> State {
        guard let disk = load(), disk.destination == state.destination else { return state }
        var merged = state
        merged.pending = disk.pending.filter { !state.done.contains($0) && $0 != state.current }
        merged.pausedByUser = disk.pausedByUser
        merged.totalFiles = max(state.totalFiles, disk.totalFiles)
        merged.fileCounts = disk.fileCounts ?? state.fileCounts
        merged.stopBelowBytes = disk.stopBelowBytes
        merged.cutoff = disk.cutoff
        return merged
    }

    /// Clears the plan only when nothing was added since the job's last look; true when cleared.
    @discardableResult
    static func finish() -> Bool {
        withPlanLock {
            if let disk = load(), !disk.pending.isEmpty || disk.current != nil { return false }
            clear()
            return true
        }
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
                let removed = base + lock.withLock { box.removed }
                let spent = Date().timeIntervalSince(began)
                commit(&state) { $0.removedFiles = removed; $0.activeSeconds += spent }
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
            commit(&state) { $0.done.append(current); $0.current = nil }
            Log.info("Pruned: \(current)")
        }

        // Space limit: deletions that free nothing (all shared, or space held elsewhere) must
        // not go on emptying the history. Three in a row without any gain stop the job.
        var lastUsed: UInt64?
        var fruitless = 0
        while true {
            state = sync(state)
            if state.stopBelowBytes != nil, !state.pending.isEmpty, let used = usedSpace(destination) {
                if let before = lastUsed { fruitless = used < before ? 0 : fruitless + 1 }
                lastUsed = used
                if fruitless >= 3 {
                    Log.warn("Cleanup: the space limit is not getting closer, \(state.pending.count) snapshot(s) kept")
                    commit(&state) { $0.pending = [] }
                    break
                }
            }
            // Space limit reached: what is left stays.
            if let stop = state.stopBelowBytes, !state.pending.isEmpty,
               let used = usedSpace(destination), used <= stop {
                Log.info("Cleanup: under the space limit, \(state.pending.count) snapshot(s) kept")
                commit(&state) { $0.pending = [] }
                break
            }
            guard let name = state.pending.first else { break }
            if isCancelled() || state.pausedByUser { throw Stop.interrupted }
            guard BackupEngine.isVolumeReallyMounted(destination.path) else { throw Stop.diskAbsent }
            // Rename under the destination lock, with the same checks as the preview: never the
            // newest snapshot, never a protected one (the 3 newest complete, referenced apps).
            var staged: URL?
            do {
                let lock = try DestinationLock(at: destination)
                defer { withExtendedLifetime(lock) {} }
                let backups = try RetentionManager.readBackups(at: destination)
                let protected = RetentionManager.protectedNames(backups, fillWithUnverified: false)
                guard let backup = backups.dropFirst().first(where: { $0.name == name }),
                      backup.timestamp < state.cutoff, !protected.contains(name) else {
                    // Gone already, or no longer eligible: skip it, do not delete it.
                    commit(&state) { $0.pending.removeAll { $0 == name } }
                    continue
                }
                // Decided and renamed in one step with the plan: what the menu said in the
                // meantime (pause, keep the rest) is read right before the point of no return.
                try withPlanLock {
                    state = sync(state)
                    guard state.pending.contains(name), !state.pausedByUser, !isCancelled() else { return }
                    let target = destination.appendingPathComponent(".deleting-\(name)-\(UUID().uuidString)")
                    try FileManager.default.moveItem(at: backup.url, to: target)
                    state.pending.removeAll { $0 == name }
                    state.current = name
                    save(state)
                    staged = target
                }
            } catch BackupError.lockExists {
                throw Stop.backupRunning
            }
            guard let staged else {
                if isCancelled() || state.pausedByUser { throw Stop.interrupted }
                continue
            }
            Log.info("Cleanup: removing \(name)")
            let finished = try removing(staged)
            EncryptedStore.markSpaceFreed(destination: destination)
            guard finished else { throw Stop.interrupted }
            commit(&state) { $0.done.append(name); $0.current = nil }
            Log.info("Pruned: \(name)")
            progress(state)
        }
        return state
    }
}
