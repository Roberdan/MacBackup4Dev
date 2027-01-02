import Foundation

struct BackupStatusFile: Codable {
    var state: String
    var phase: String          // F-21: scanning | copying | linking | finalizing | cancelled
    var startedAt: String
    var lastCompleted: String
    var lastDurationSecs: Double
    var filesTotal: UInt64
    var filesDone: UInt64
    var bytesCopied: UInt64
    var bytesPerSec: UInt64
    var etaSecs: UInt64
    var errors: UInt64
    var filesSkipped: UInt64
    var currentFile: String
    // 3.0: what the last finished backup was worth. Optional so older status files decode.
    var lastResult: String?            // "complete" | "incomplete"
    var lastCompleteAt: String?        // ISO 8601 of the newest complete snapshot
    var incompleteReasons: [String]?
    var lastSnapshot: String?
    var scanFinished: Bool?
    var finalizationStepStartedAt: String?
    var applications: AppCapture.Summary?
    /// Items added to the settings by themselves for the last backup; nil in status files from
    /// before 4.3.2, where nobody recorded it.
    var autoIncluded: [String]?
    /// Phases of the running backup so far, or of the last one.
    var timings: PhaseTimings?
    /// Closing the store after the last backup, until the next snapshot records it.
    var storeClose: PhaseTimings.StoreClose?

    var finalizationStepDate: Date? {
        guard state == "running", phase == "finalizing",
              let finalizationStepStartedAt else { return nil }
        return ISO8601DateFormatter().date(from: finalizationStepStartedAt)
    }

    mutating func beginFinalizationStep(_ message: String, at date: Date) {
        phase = "finalizing"
        etaSecs = 0
        currentFile = message
        finalizationStepStartedAt = ISO8601DateFormatter().string(from: date)
    }

    var progressFraction: Double? {
        guard state == "running", phase == "copying", scanFinished == true, filesTotal > 0 else { return nil }
        return min(0.99, Double(filesDone) / Double(filesTotal))
    }

    var progressDetail: String {
        guard state == "running" else { return "" }
        if phase == "finalizing" { return "Verifica finale" }
        guard scanFinished == true else { return "Totale in calcolo" }
        if etaSecs > 0 { return "Copia: circa \(Fmt.formatDuration(Double(etaSecs)))" }
        return "Copia in corso"
    }

    mutating func updateCopyProgress(discovered: UInt64, completed: UInt64, scanFinished: Bool,
                                     bytesCopied: UInt64, elapsed: TimeInterval) {
        filesTotal = discovered
        filesDone = completed
        self.scanFinished = scanFinished
        self.bytesCopied = bytesCopied
        phase = scanFinished ? "copying" : "scanning"
        let rate = elapsed.isFinite && elapsed > 0 ? Double(bytesCopied) / max(1, elapsed) : 0
        bytesPerSec = rate < Double(UInt64.max) ? UInt64(rate) : UInt64.max
        etaSecs = 0
        if scanFinished && completed > 0 && discovered > completed && elapsed.isFinite && elapsed > 0 {
            let estimate = ceil(Double(discovered - completed) * elapsed / Double(completed))
            if estimate < Double(UInt64.max) { etaSecs = UInt64(estimate) }
        }
    }

    enum CodingKeys: String, CodingKey {
        case state
        case phase
        case startedAt = "started_at"
        case lastCompleted = "last_completed"
        case lastDurationSecs = "last_duration_secs"
        case filesTotal = "files_total"
        case filesDone = "files_done"
        case bytesCopied = "bytes_copied"
        case bytesPerSec = "bytes_per_sec"
        case etaSecs = "eta_secs"
        case errors
        case filesSkipped = "files_skipped"
        case currentFile = "current_file"
        case lastResult = "last_result"
        case lastCompleteAt = "last_complete_at"
        case incompleteReasons = "incomplete_reasons"
        case lastSnapshot = "last_snapshot"
        case scanFinished = "scan_finished"
        case finalizationStepStartedAt = "finalization_step_started_at"
        case applications
        case autoIncluded = "auto_included"
        case timings
        case storeClose = "store_close"
    }

    init(state: String = "idle", phase: String = "",
         startedAt: String = "", lastCompleted: String = "",
         lastDurationSecs: Double = 0,
         filesTotal: UInt64 = 0, filesDone: UInt64 = 0,
         bytesCopied: UInt64 = 0, bytesPerSec: UInt64 = 0,
         etaSecs: UInt64 = 0, errors: UInt64 = 0,
         filesSkipped: UInt64 = 0, currentFile: String = "") {
        self.state = state; self.phase = phase; self.startedAt = startedAt
        self.lastCompleted = lastCompleted; self.lastDurationSecs = lastDurationSecs
        self.filesTotal = filesTotal; self.filesDone = filesDone
        self.bytesCopied = bytesCopied; self.bytesPerSec = bytesPerSec
        self.etaSecs = etaSecs; self.errors = errors
        self.filesSkipped = filesSkipped; self.currentFile = currentFile
    }
}

struct CoverageReport: Codable {
    var checkedAt: String
    var gaps: [CoverageGap]
    /// False when the check ran out of time or the backup was stopped: `gaps` then holds what
    /// it found plus what the previous check found and this one could not check again.
    /// Nil in reports written before 4.3.3 and by `coverage` on the command line.
    var complete: Bool? = nil
    var incompleteReason: String? = nil
    /// Folders and files left out because they are only in the cloud or could not be opened.
    var unchecked: Int? = nil
    /// Databases outside the settings that the backup which wrote this report found and saved by
    /// itself, recorded in its snapshot: no longer gaps. The next preparation writes them into the
    /// settings without announcing them again. Nil before 4.3.3 and when there were none.
    var addedByBackup: [CoverageGap]? = nil
}

struct BackupErrorFile: Codable {
    var total: Int
    var timestamp: String
    var categories: [String: ErrorCategoryInfo]
}

struct ErrorCategoryInfo: Codable {
    var count: Int
    var files: [String]
}

final class StatusWriter {
    private static let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
    static let directory = "\(home)/.local/share/macbackup4dev"
    static let statusPath = "\(directory)/status.json"
    static let errorPath = "\(directory)/errors.json"
    static let coveragePath = "\(directory)/coverage.json"

    /// Tests point this somewhere else: a test must never overwrite the real status while
    /// a real backup is running.
    let statusPath: String
    let errorPath: String
    let coveragePath: String
    /// What the settings gained by themselves for runs that could not start, until a snapshot
    /// records it. A file of its own: a running backup keeps rewriting the status file.
    let pendingAdditionsPath: String

    init(directory: String = StatusWriter.directory) {
        statusPath = "\(directory)/status.json"
        errorPath = "\(directory)/errors.json"
        coveragePath = "\(directory)/coverage.json"
        pendingAdditionsPath = "\(directory)/auto-included-pending.json"
    }

    func write(status: BackupStatusFile) throws {
        try writeJSON(status, to: URL(fileURLWithPath: statusPath))
    }

    /// The store is closed after the run wrote its last status.
    func recordStoreClose(snapshot: String, seconds: Double) throws {
        guard var status = read() else { return }
        status.storeClose = PhaseTimings.StoreClose(snapshot: snapshot, seconds: seconds)
        if status.lastSnapshot == snapshot { status.timings?.seconds[BackupPhase.storeClose.rawValue] = seconds }
        try write(status: status)
    }

    func writeErrors(errors: BackupErrorFile) throws {
        try writeJSON(errors, to: URL(fileURLWithPath: errorPath))
    }

    func writeCoverage(_ report: CoverageReport) throws {
        try writeJSON(report, to: URL(fileURLWithPath: coveragePath))
    }

    func readPendingAdditions() -> [String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: pendingAdditionsPath)) else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    /// An empty list removes the file: nothing is owed.
    func writePendingAdditions(_ paths: [String]) throws {
        if paths.isEmpty {
            do { try FileManager.default.removeItem(atPath: pendingAdditionsPath) }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {}
            return
        }
        try writeJSON(paths, to: URL(fileURLWithPath: pendingAdditionsPath))
    }

    func readCoverage() -> CoverageReport? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: coveragePath)) else { return nil }
        return try? JSONDecoder().decode(CoverageReport.self, from: data)
    }

    func read() -> BackupStatusFile? {
        let url = URL(fileURLWithPath: statusPath)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(BackupStatusFile.self, from: data)
    }

    private func writeJSON<T: Encodable>(_ payload: T, to fileURL: URL) throws {
        let fileManager = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(payload)

        // Atomic write: write to temp then replace in one operation
        try data.write(to: fileURL, options: [.atomic])
    }
}
