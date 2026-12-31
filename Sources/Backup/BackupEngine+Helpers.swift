import Foundation
import Darwin

// MARK: - Utility helpers for BackupEngine

extension BackupEngine {

    // F-03: Verify via mountedVolumeURLs — statfs() passes on stale /Volumes/ mountpoints
    // that point to internal disk paths, causing backup to silently target the wrong disk.
    static func isVolumeReallyMounted(_ path: String) -> Bool {
        // Hidden volumes included: the encrypted store is mounted "nobrowse" (not in the Finder).
        guard let vols = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: []) else { return false }
        // isDirectory: given, so no stat: a volume under check would block it (2026-12-10).
        let target = URL(fileURLWithPath: path, isDirectory: true).standardized.path
        return vols.contains { vol in
            let vp = vol.standardized.path
            if target.hasPrefix("/Volumes/") && !vp.hasPrefix("/Volumes/") { return false }
            return target == vp || target.hasPrefix(vp == "/" ? vp : vp + "/")
        }
    }

    static func preflightWriteTest(at destURL: URL) -> Bool {
        let testURL = destURL.appendingPathComponent(".rustymacbackup-write-test-\(Int.random(in: 0...999_999))")
        do {
            try "test".write(to: testURL, atomically: true, encoding: .utf8)
            try FileManager.default.removeItem(at: testURL)
            return true
        } catch {
            return false
        }
    }

    // F-01: Check age (>2h) and active lock before removing — avoids deleting dirs
    // that belong to a concurrent backup that hasn't yet acquired the lock.
    static func cleanStaleInProgress(at destURL: URL, isCancelled: () -> Bool = { false }) {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: destURL,
            includingPropertiesForKeys: [.creationDateKey],
            options: []) else { return }
        let staleThreshold: TimeInterval = 2 * 3600
        let lockPath = destURL.appendingPathComponent("rustymacbackup.lock").path
        let activePID: Int32? = {
            guard let content = try? String(contentsOfFile: lockPath, encoding: .utf8) else { return nil }
            let first = content.split(separator: "\n").first.map(String.init) ?? content
            return Int32(first.trimmingCharacters(in: .whitespaces))
        }()
        // `.deleting-*` are snapshots retention already renamed away, then failed to remove.
        for url in contents where url.lastPathComponent.hasPrefix("in-progress-")
            || url.lastPathComponent.hasPrefix(".deleting-") {
            let values = try? url.resourceValues(forKeys: [.creationDateKey])
            let age = Date().timeIntervalSince(values?.creationDate ?? .distantPast)
            guard age > staleThreshold else { continue }
            // "Libera spazio" is removing it right now, or will resume it: its job, not ours.
            if url.lastPathComponent.hasPrefix(".deleting-"), CleanupJob.isRunning || CleanupJob.load() != nil { continue }
            // A stop ends the cleanup between two runs; the rest goes at the next backup.
            if isCancelled() { return }
            // The marker holds this very backup's PID (it is written just before): only another
            // live process means the run may still be in use. Checking our own PID skipped every
            // stale run since the marker moved before the cleanup (14 left on 2026-11-01).
            if let pid = activePID, pid != ProcessInfo.processInfo.processIdentifier,
               Darwin.kill(pid, 0) == 0 { continue }
            do {
                try SnapshotRemoval.remove(url)
                Log.info("Cleaned stale in-progress dir: \(url.lastPathComponent)")
                EncryptedStore.markSpaceFreed(destination: destURL)
            } catch {
                Log.error("Cannot remove stale \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    static func diskFreeSpace(at path: String) -> UInt64 {
        var buf = statfs()
        guard statfs(path, &buf) == 0 else { return 0 }
        return buf.f_bavail * UInt64(buf.f_bsize)
    }

    static func findLatestBackup(at destURL: URL) -> URL? {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: destURL, includingPropertiesForKeys: nil) else { return nil }
        // Match YYYY-MM-DD_HHMMSS format
        let candidates = contents.filter { url in
            let name = url.lastPathComponent
            guard name.count == 17 else { return false }
            let parts = name.split(separator: "_", maxSplits: 1)
            return parts.count == 2 && parts[0].count == 10 && parts[1].count == 6
                && parts[0].allSatisfy({ $0.isNumber || $0 == "-" })
                && parts[1].allSatisfy({ $0.isNumber })
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        return candidates.last
    }

    // F-01: Lock file format: "PID\nTIMESTAMP\nSESSION_UUID" — richer stale detection.
    /// Returns the session written, to pass to `releaseLock`.
    @discardableResult
    static func acquireLock(at path: String) throws -> String {
        let fm = FileManager.default
        if fm.fileExists(atPath: path) {
            if let content = try? String(contentsOfFile: path, encoding: .utf8),
               BackupLockFile.holderIsLive(content) {
                throw BackupError.lockExists
            }
            try? fm.removeItem(atPath: path)
        }
        let session = UUID().uuidString
        let pid = ProcessInfo.processInfo.processIdentifier
        let content = "\(pid)\n\(ISO8601DateFormatter().string(from: Date()))\n\(session)"
        BackupLockFile.begin(session)
        do { try content.write(toFile: path, atomically: true, encoding: .utf8) }
        catch { BackupLockFile.end(session); throw error }
        return session
    }

    static func releaseLock(at path: String, session: String) {
        BackupLockFile.end(session)
        try? FileManager.default.removeItem(atPath: path)
    }
}

/// Who holds `rustymacbackup.lock` (scar 2026-12-30): the menu app runs backups in its own
/// process, so the marker holds the app's PID. A run that failed while the NAS was gone could
/// not delete it; when the store came back the marker named the live app and every later
/// backup stopped at "C'è già un backup in corso" for a day. A marker with this process's PID is
/// live only while the run that wrote it (its session) is still going here.
enum BackupLockFile {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var sessions: Set<String> = []

    static func begin(_ session: String) { lock.lock(); sessions.insert(session); lock.unlock() }
    static func end(_ session: String) { lock.lock(); sessions.remove(session); lock.unlock() }

    /// True when the marker's process still runs that backup. Unreadable markers count as live.
    static func holderIsLive(_ content: String, ownPID: Int32 = ProcessInfo.processInfo.processIdentifier,
                             processAlive: (Int32) -> Bool = { Darwin.kill($0, 0) == 0 || errno == EPERM }) -> Bool {
        let lines = content.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = lines.first, let pid = Int32(first), pid > 0 else { return false }
        if pid == ownPID {
            guard lines.count >= 3 else { return false }
            lock.lock(); defer { lock.unlock() }
            return sessions.contains(lines[2])
        }
        return processAlive(pid)
    }

    static func holderIsLive(atPath path: String) -> Bool {
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        return holderIsLive(content)
    }
}

extension BackupEngine {

    // F-06: Delegate to ErrorReporter — semantic keys (permission_denied, not_found, etc.)
    // Removed duplicate categorizeErrors() that used Swift type names as keys.

    static func formatBytes(_ bytes: UInt64) -> String {
        if bytes >= 1_073_741_824 { return String(format: "%.1f GB", Double(bytes) / 1_073_741_824) }
        if bytes >= 1_048_576    { return String(format: "%.1f MB", Double(bytes) / 1_048_576) }
        if bytes >= 1_024        { return String(format: "%.1f KB", Double(bytes) / 1_024) }
        return "\(bytes) B"
    }

    static func processFile(entry: FileEntry, destFile: String, prevFile: String?,
                            completeFile: String? = nil,
                            protectionGuard: RightsManagementGuard = RightsManagementGuard(),
                            directories: BackupDirectories = BackupDirectories(),
                            compression: StoreCompression? = nil,
                            isCloudOnly: (String) -> Bool = CoverageAuditor.isCloudOnly) async -> FileResult {
        guard isCloudOnly(entry.absolutePath) else {
            return saveFile(entry: entry, destFile: destFile, prevFile: prevFile,
                            protectionGuard: protectionGuard, directories: directories, compression: compression)
        }
        // Only in iCloud (2026-12-09: 37,099 Documents files evicted by macOS, every one an error,
        // because the protection check reads the source first). Unchanged since the last backup:
        // the previous copy has the same content, so it is the one inspected and linked, and
        // nothing is downloaded. New or changed: downloaded on this thread, then saved as usual.
        // The newest snapshot may be an incomplete one that failed on this very file: the last
        // complete one is tried as well.
        for prev in [prevFile, completeFile].compactMap({ $0 })
        where HardLinker.shouldHardLink(sourcePath: entry.absolutePath, sourceSize: entry.size,
                                        sourceMtime: entry.mtime, previousBackupPath: prev) {
            do {
                if let reason = try protectionGuard.skipReason(forFileAt: prev) {
                    return .skipped(path: entry.relativePath, reason: reason)
                }
                try directories.prepare(URL(fileURLWithPath: destFile).deletingLastPathComponent().path)
                try HardLinker.hardLink(from: prev, to: destFile)
                return .hardlinked
            } catch {
                Log.warn("Cloud-only \(entry.relativePath): previous copy not reusable (\(error.localizedDescription)); downloading")
            }
        }
        return CoverageAuditor.withDownloads {
            _ = GitSafety.download(entry.absolutePath)
            return saveFile(entry: entry, destFile: destFile, prevFile: prevFile,
                            protectionGuard: protectionGuard, directories: directories, compression: compression)
        }
    }

    private static func saveFile(entry: FileEntry, destFile: String, prevFile: String?,
                                 protectionGuard: RightsManagementGuard,
                                 directories: BackupDirectories, compression: StoreCompression?) -> FileResult {
        // Apply the user's exclusion before both hard links and copies. Old snapshots
        // remain untouched, but excluded files must not enter a new snapshot.
        do {
            if let reason = try protectionGuard.skipReason(forFileAt: entry.absolutePath) {
                if reason.hasPrefix("Protection inspection failed") {
                    Log.warn("\(entry.relativePath): \(reason)")
                }
                return .skipped(path: entry.relativePath, reason: reason)
            }
        } catch {
            return deletedDuringBackup(entry) ?? .error(path: entry.relativePath, error: error)
        }

        let fm = FileManager.default
        let destDir = URL(fileURLWithPath: destFile).deletingLastPathComponent().path
        do {
            try directories.prepare(destDir)
        } catch {
            return .error(path: entry.relativePath, error: error)
        }

        // Attempt hard link from previous backup
        if let prev = prevFile,
           HardLinker.shouldHardLink(sourcePath: entry.absolutePath, sourceSize: entry.size,
                                     sourceMtime: entry.mtime, previousBackupPath: prev) {
            if (try? HardLinker.hardLink(from: prev, to: destFile)) != nil {
                return .hardlinked
            }
        }

        // Fall back to a copy without clone flags.
        func copy() throws -> FileResult {
            if compression?.copy(from: entry.absolutePath, to: destFile) != true {
                try HardLinker.copyFile(from: entry.absolutePath, to: destFile)
                HardLinker.preserveModificationTime(at: destFile, mtime: entry.mtime)
            }
            return .copied(bytes: entry.size)
        }
        do {
            return try copy()
        } catch {
            directories.invalidate(destDir)
            if let gone = deletedDuringBackup(entry) { return gone }
            guard !fm.fileExists(atPath: destDir) else {
                return .error(path: entry.relativePath, error: error)
            }
            do {
                try directories.prepare(destDir)
                return try copy()
            } catch {
                directories.invalidate(destDir)
                return deletedDuringBackup(entry) ?? .error(path: entry.relativePath, error: error)
            }
        }
    }

    static let deletedDuringBackupReason = "cancellato durante il backup"

    /// Deleted between the scan and its copy (2026-11-29: a git branch removed by another
    /// program): nothing is left to save, so it is recorded, not an error. A file iCloud moved
    /// off the Mac leaves its `.<name>.icloud` placeholder: that one stays an error.
    static func deletedDuringBackup(_ entry: FileEntry) -> FileResult? {
        var info = stat()
        guard lstat(entry.absolutePath, &info) != 0, errno == ENOENT else { return nil }
        let url = URL(fileURLWithPath: entry.absolutePath)
        let placeholder = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud").path
        guard lstat(placeholder, &info) != 0 else { return nil }
        return .skipped(path: entry.relativePath, reason: deletedDuringBackupReason)
    }

    static func processResult(_ result: FileResult, stats: inout BackupStats,
                               errors: inout [(path: String, error: Error)],
                               skips: inout [(path: String, reason: String)]) {
        switch result {
        case .hardlinked:
            stats.filesHardlinked += 1
        case .copied(let bytes):
            stats.filesCopied += 1
            stats.bytesCopied += bytes
        case .skipped(let path, let reason):
            stats.filesSkipped += 1
            skips.append((path: path, reason: reason))
        case .error(let path, let err):
            // The exact reason per file: "permesso negato" alone cannot be acted upon.
            if errors.count < 200 { Log.warn("Not copied: \(path): \(err.localizedDescription)") }
            errors.append((path: path, error: err))
        }
    }

    /// Check if iCloud Desktop & Documents sync is enabled.
    static func isiCloudDesktopActive() -> Bool {
        let desktop = UserDefaults(suiteName: "com.apple.finder")?.bool(forKey: "FXICloudDriveDesktop") ?? false
        let docs = UserDefaults(suiteName: "com.apple.finder")?.bool(forKey: "FXICloudDriveDocuments") ?? false
        return desktop || docs
    }
}
