import Foundation

/// Makes the compressed copies of one backup run and counts what they gained. Shared by the copy
/// workers. A failure is logged and counted, never thrown: the caller makes the usual copy.
final class StoreCompression: @unchecked Sendable {
    struct Summary: Codable, Equatable {
        var files = 0
        /// Size of the compressed files as programs see it.
        var logicalBytes: UInt64 = 0
        /// Space those files would take uncompressed, and the space they take (`st_blocks`).
        var plainBytes: UInt64 = 0
        var storedBytes: UInt64 = 0
        /// Time of all workers together: whole compressed copies (reading and writing included)
        /// and the attempts on files then copied as usual.
        var seconds: Double = 0
        var failures = 0

        var savedBytes: UInt64 { plainBytes > storedBytes ? plainBytes - storedBytes : 0 }
    }

    /// Source, destination. Nil: not worth compressing.
    typealias Copy = @Sendable (String, String) throws -> FileCompression.Saved?

    private static let loggedFailures = 20
    private let lock = NSLock()
    private let copyCompressed: Copy
    private var total = Summary()

    init(copy: @escaping Copy = { try FileCompression.copy(from: $0, to: $1) }) { copyCompressed = copy }

    /// Whether this run compresses: on by default in an encrypted store, elsewhere only when the
    /// settings ask for it, and never on a volume that cannot hold compressed files.
    static func isEnabled(_ config: Config) -> Bool {
        guard config.performance.compress ?? (config.encryption.setup != nil) else { return false }
        return FileCompression.isSupported(at: config.destination.path)
    }

    /// False when there is no compressed copy at `destination`: the usual one is to be made.
    func copy(from source: String, to destination: String) -> Bool {
        let started = PhaseClock.now()
        var saved: FileCompression.Saved?
        var problem: Error?
        do { saved = try copyCompressed(source, destination) } catch { problem = error }
        let elapsed = PhaseClock.now() - started
        let failures = lock.withLock { () -> Int in
            total.seconds += elapsed
            if let saved {
                total.files += 1
                total.logicalBytes += saved.logicalBytes
                total.plainBytes += saved.plainBytes
                total.storedBytes += saved.storedBytes
            }
            if problem != nil { total.failures += 1 }
            return total.failures
        }
        if let problem, failures <= Self.loggedFailures {
            Log.warn("Not compressed, copied as usual: \(source): \(problem.localizedDescription)")
        }
        return saved != nil
    }

    var summary: Summary { lock.withLock { total } }
}
