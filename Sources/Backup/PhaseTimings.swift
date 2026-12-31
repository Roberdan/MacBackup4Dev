import Foundation
import Darwin

/// The parts of a backup that are timed, in the order they happen.
enum BackupPhase: String, CaseIterable {
    case prepare
    case nasMount = "nas_mount"
    case storeOpen = "store_open"
    case checks
    case scan
    case copy
    case git
    case coverage
    case databases
    case applications
    case finalize
    case environment
    case worktrees
    case storeClose = "store_close"
}

/// How long each phase of a backup took, saved in the manifest and in `status.json`.
struct PhaseTimings: Codable, Equatable {
    struct StoreClose: Codable, Equatable {
        var snapshot: String
        var seconds: Double
    }

    /// Seconds by `BackupPhase.rawValue`; a phase that did not run is absent. The scan runs while
    /// files are copied: its time is inside `copy`, not added to it.
    var seconds: [String: Double] = [:]
    /// From the preparation to the end of the maintenance, without closing the store.
    var totalSeconds: Double = 0
    /// "nas", "encrypted" or "disk".
    var destination: String?
    /// Time of all copy workers together: what the compression time is compared with.
    var copyWorkerSeconds: Double?
    /// The store is closed after its manifest is written: the next backup records how long it took.
    var previousStoreClose: StoreClose?

    subscript(phase: BackupPhase) -> Double? { seconds[phase.rawValue] }

    static func destinationKind(_ config: Config) -> String {
        if config.encryption.networkShare != nil { return "nas" }
        return config.encryption.setup != nil ? "encrypted" : "disk"
    }

    static func megabytesPerSecond(_ bytes: UInt64, _ seconds: Double?) -> Double? {
        guard let seconds, seconds > 0 else { return nil }
        return Double(bytes) / 1_048_576 / seconds
    }
}

/// Times one backup: one phase at a time, plus the ones that overlap it. It never goes back and
/// does not count the time the Mac sleeps.
final class PhaseClock: @unchecked Sendable {
    static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000 }

    private let lock = NSLock()
    private let started = PhaseClock.now()
    private let before: Double
    private var seconds: [String: Double]
    private var current: (phase: BackupPhase, since: Double)?
    private var workerSeconds: Double = 0

    /// `earlier` holds the phases timed before the engine started.
    init(earlier: [BackupPhase: Double] = [:]) {
        seconds = Dictionary(uniqueKeysWithValues: earlier.map { ($0.key.rawValue, $0.value) })
        before = earlier.values.reduce(0, +)
        for phase in BackupPhase.allCases { if let time = earlier[phase] { Self.log(phase, time) } }
    }

    static func log(_ phase: BackupPhase, _ seconds: Double, detail: String = "") {
        Log.info("Phase \(phase.rawValue): \(String(format: "%.2f", seconds)) s\(detail)")
    }

    /// Ends the current phase and starts `phase`. A phase entered twice adds up.
    func enter(_ phase: BackupPhase) {
        lock.withLock { closeCurrent(); current = (phase, Self.now()) }
    }

    func end() { lock.withLock { closeCurrent() } }

    private func closeCurrent() {
        guard let current else { return }
        seconds[current.phase.rawValue, default: 0] += Self.now() - current.since
        self.current = nil
    }

    /// A phase that runs alongside the current one.
    func record(_ phase: BackupPhase, _ time: Double) {
        lock.withLock { seconds[phase.rawValue, default: 0] += time }
    }

    func addWorker(_ time: Double) { lock.withLock { workerSeconds += time } }

    /// What was measured so far, the current phase included.
    var elapsed: (seconds: [String: Double], total: Double, workers: Double) {
        lock.withLock {
            var all = seconds
            let now = Self.now()
            if let current { all[current.phase.rawValue, default: 0] += now - current.since }
            return (all, before + now - started, workerSeconds)
        }
    }
}
