import Foundation

/// Asks the backup volume whether a folder is there without ever blocking the caller for long.
/// Scar 2026-12-10: macOS checked the encrypted store after an unclean close (fsck_apfs) and
/// every stat on it waited; the menu app did that stat on the main thread and froze ("not
/// responding"). The stat runs on a background thread; the caller waits at most `patience`,
/// and while one is still pending no other is started and the answer is `.busy`.
final class StoreProbe: @unchecked Sendable {
    enum Answer: Equatable { case present, absent, busy }

    private let lock = NSLock()
    private var pending = false
    private let check: @Sendable (String) -> Bool

    init(check: @escaping @Sendable (String) -> Bool = { StoreProbe.isDirectory($0) }) {
        self.check = check
    }

    static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    func answer(_ path: String, patience: TimeInterval = 0.5) -> Answer {
        let started: Bool = lock.withLock {
            if pending { return false }
            pending = true
            return true
        }
        guard started else { return .busy }
        final class Box: @unchecked Sendable { var value: Bool? }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async { [self, check] in
            let found = check(path)
            lock.withLock { box.value = found; pending = false }
            done.signal()
        }
        guard done.wait(timeout: .now() + patience) == .success else { return .busy }
        return lock.withLock { box.value == true ? .present : .absent }
    }
}
