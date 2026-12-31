import Foundation

/// Compresses the new copies of one backup run and counts what it gained. Shared by the copy
/// workers. A failure is logged and counted, never thrown: the plain copy is already in place.
final class StoreCompression: @unchecked Sendable {
    struct Summary: Codable, Equatable {
        var files = 0
        /// Size of the compressed files as programs see it.
        var logicalBytes: UInt64 = 0
        /// Space those files would take uncompressed, and the space they take (`st_blocks`).
        var plainBytes: UInt64 = 0
        var storedBytes: UInt64 = 0
        /// Time of all workers together, files tried and left plain included.
        var seconds: Double = 0
        var failures = 0

        var savedBytes: UInt64 { plainBytes > storedBytes ? plainBytes - storedBytes : 0 }
    }

    typealias Compress = @Sendable (String) throws -> FileCompression.Saved?

    private static let loggedFailures = 20
    private let lock = NSLock()
    private let compress: Compress
    private var total = Summary()

    init(compress: @escaping Compress = { try FileCompression.compress($0) }) { self.compress = compress }

    /// Whether this run compresses: on by default in an encrypted store, elsewhere only when the
    /// settings ask for it, and never on a volume that cannot hold compressed files.
    static func isEnabled(_ config: Config) -> Bool {
        guard config.performance.compress ?? (config.encryption.setup != nil) else { return false }
        return FileCompression.isSupported(at: config.destination.path)
    }

    func apply(to path: String) {
        let started = PhaseClock.now()
        var saved: FileCompression.Saved?
        var problem: Error?
        do { saved = try compress(path) } catch { problem = error }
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
            Log.warn("Not compressed, plain copy kept: \(path): \(problem.localizedDescription)")
        }
    }

    var summary: Summary { lock.withLock { total } }
}
