import Darwin
import Foundation

enum WebsiteArchiveError: LocalizedError, Equatable {
    case invalidPath(String), invalidPattern(String), invalidSiteID(String), invalidPage(String)
    case unexpectedFile(String), missingFile(String), damagedAsset(String)
    case noPages, inUse, finished
    case system(String, Int32)

    var errorDescription: String? {
        switch self {
        case .invalidPath(let path): return "Percorso non ammesso nella copia del sito: \(path)"
        case .invalidPattern(let pattern): return "Regola per i valori variabili non valida: \(pattern)"
        case .invalidSiteID(let id): return "Identificativo del sito non valido: \(id)"
        case .invalidPage(let url): return "Pagina non valida: \(url)"
        case .unexpectedFile(let path): return "File inatteso nella copia del sito: \(path)"
        case .missingFile(let path): return "Manca un file nella copia del sito: \(path)"
        case .damagedAsset(let path): return "File rovinato nella copia del sito: \(path)"
        case .noPages: return "Nessuna pagina trovata: la copia precedente resta com'è"
        case .inUse: return "Una copia di questo sito è già in corso"
        case .finished: return "Questa copia del sito è già conclusa"
        case .system(let call, let code): return "\(call): \(String(cString: strerror(code)))"
        }
    }
}

/// The folders of one website: `current/` (what the Mac backup saves), `staging/` (the crawl in
/// progress), `previous/` (the copy before the last one).
struct WebsiteArchive {
    /// Not `~/.local/share`: it is in the default exclusions.
    static var defaultRoot: URL { root(home: AppIdentity.home) }
    static func root(home: String) -> URL {
        URL(fileURLWithPath: home + "/Library/Application Support/\(AppIdentity.name)/Websites")
    }

    let siteID: String
    let folder: URL
    var current: URL { folder.appendingPathComponent("current") }
    var staging: URL { folder.appendingPathComponent("staging") }
    var previous: URL { folder.appendingPathComponent("previous") }
    /// Half-written files and downloads, outside every tree: a leftover can never be published.
    var partial: URL { folder.appendingPathComponent(".partial") }

    init(siteID: String, root: URL = WebsiteArchive.defaultRoot) throws {
        guard WebsiteLayout.isHex(siteID, 32) else { throw WebsiteArchiveError.invalidSiteID(siteID) }
        self.siteID = siteID
        folder = root.appendingPathComponent(siteID)
    }

    func currentManifest() -> WebsiteManifest? { WebsiteManifest.read(from: current) }
    /// The crawl in progress, interrupted, refused or waiting to be put in place.
    func savedProgress() -> WebsiteProgress? {
        WebsiteJSON.read(WebsiteProgress.self, staging.appendingPathComponent(WebsiteLayout.progress))
    }

    private var lockFile: String { folder.appendingPathComponent(".lock").path }

    /// One writer per site. Held until the descriptor is closed, or the process ends.
    func lock() throws -> Int32 {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let descriptor = open(lockFile, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw WebsiteArchiveError.system("open", errno) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            throw code == EWOULDBLOCK ? WebsiteArchiveError.inUse : .system("flock", code)
        }
        // For the app, which can ask a copy it did not start to stop. Emptied first: an old number
        // could belong to anybody.
        let owner = Data(String(getpid()).utf8)
        if ftruncate(descriptor, 0) == 0 { _ = owner.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, 0) } }
        return descriptor
    }

    /// Whether somebody is writing. It only asks: taking the lock, even for an instant, could turn
    /// away a crawl that starts right then.
    var isInUse: Bool {
        let descriptor = open(lockFile, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var query = Darwin.flock()
        query.l_type = Int16(F_WRLCK)
        query.l_whence = Int16(SEEK_SET)
        return fcntl(descriptor, F_GETLK, &query) == 0 && query.l_type != Int16(F_UNLCK)
    }

    /// The process that is writing, if any.
    var owner: Int32? {
        guard isInUse, let text = try? String(contentsOfFile: lockFile, encoding: .utf8), let pid = Int32(text), isInUse else { return nil }
        return pid
    }

    private var pauseMark: String { folder.appendingPathComponent(".paused-by-user").path }
    /// The user stopped this copy: the app does not go on with it by itself. The next run forgets it.
    var isPausedByUser: Bool { FileManager.default.fileExists(atPath: pauseMark) }
    func setPausedByUser(_ isPaused: Bool) {
        guard isPaused else { unlink(pauseMark); return }
        if FileManager.default.fileExists(atPath: folder.path) { FileManager.default.createFile(atPath: pauseMark, contents: nil) }
    }

    /// Puts the folders in order after a crash around the exchange. The progress file tells the trees
    /// apart: a crawl in progress always has one, a published or replaced copy never does.
    /// Call only while holding the site's lock.
    func recover() throws {
        let fm = FileManager.default
        let leftover = current.appendingPathComponent(WebsiteLayout.progress)
        if fm.fileExists(atPath: leftover.path) { try fm.removeItem(at: leftover) }
        if fm.fileExists(atPath: staging.path),
           !fm.fileExists(atPath: staging.appendingPathComponent(WebsiteLayout.progress).path) {
            if fm.fileExists(atPath: current.path), WebsiteManifest.read(from: staging) != nil {
                try keepAsPrevious()
            } else {
                Log.warn("Website \(siteID): discarding a staging folder with no progress")
                try fm.removeItem(at: staging)
            }
        }
        if fm.fileExists(atPath: partial.path) { try fm.removeItem(at: partial) }
        try fm.createDirectory(at: partial, withIntermediateDirectories: true)
    }

    /// Makes `staging/` the current copy in one step: a reader sees the old tree or the new one.
    func exchange(using rename: WebsiteSwapGate.Rename) throws {
        let exists = FileManager.default.fileExists(atPath: current.path)
        guard rename(staging.path, current.path, UInt32(exists ? RENAME_SWAP : RENAME_EXCL)) == 0 else {
            throw WebsiteArchiveError.system("renamex_np", errno)
        }
        // The new copy is in place: tidying up can fail and is completed by `recover`.
        do {
            try FileManager.default.removeItem(at: current.appendingPathComponent(WebsiteLayout.progress))
            if exists { try keepAsPrevious() }
        } catch {
            Log.warn("Website \(siteID): cleanup after the exchange postponed: \(error.localizedDescription)")
        }
    }

    private func keepAsPrevious() throws {
        if FileManager.default.fileExists(atPath: previous.path) { try FileManager.default.removeItem(at: previous) }
        try FileManager.default.moveItem(at: staging, to: previous)
    }
}

/// When the new copy may take the place of the old one: never while the Mac backup reads it.
struct WebsiteSwapGate {
    typealias Rename = (String, String, UInt32) -> Int32

    var backupIsRunning: () -> Bool = { WebsiteSwapGate.macBackupIsRunning() }
    var wait: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    var interval: TimeInterval = 60
    var limit: TimeInterval = 6 * 3600
    /// Asked to stop while waiting: the copy stays ready and the next run puts it in place.
    var isCancelled: () -> Bool = { false }
    var rename: Rename = { renamex_np($0, $1, $2) }

    /// Only looks: it never takes `DestinationLock`. The engine takes its marker before it writes
    /// "running", so "running" with a reachable destination and no live marker is a crashed backup;
    /// with an unreachable destination nobody can tell, and the exchange waits.
    static func macBackupIsRunning(
        status: StatusWriter = StatusWriter(),
        destination: String? = (try? Config.load(from: Config.defaultPath))?.destination.path
    ) -> Bool {
        if let destination, BackupLockFile.holderIsLive(atPath: destination + "/rustymacbackup.lock") { return true }
        guard status.read()?.state == "running" else { return false }
        return destination.map { !FileManager.default.fileExists(atPath: $0) } ?? true
    }
}
