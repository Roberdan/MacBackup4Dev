import Foundation

/// `perf [--last N]`: where the time of the last complete backups went, one row each.
enum PerfReport {
    static let defaultRows = 10

    private static let columns: [(phase: BackupPhase, title: String)] = [
        (.prepare, "prepara"), (.nasMount, "nas"), (.storeOpen, "apre"), (.checks, "controlli"),
        (.scan, "scan*"), (.copy, "copia"), (.git, "git"), (.coverage, "copertura"),
        (.databases, "database"), (.applications, "app"), (.finalize, "chiude"),
        (.environment, "ambiente"), (.worktrees, "worktree"), (.storeClose, "smonta"),
    ]

    /// `--last N`; nil when the arguments are not valid.
    static func rows(from arguments: [String]) -> Int? {
        if arguments.isEmpty { return defaultRows }
        guard arguments.count == 2, arguments[0] == "--last", let count = Int(arguments[1]), count > 0 else { return nil }
        return count
    }

    /// `snapshots` newest first. A snapshot made before the measurement shows what its manifest
    /// already said (files, bytes, total time) and "-" for the rest.
    static func lines(snapshots: [SnapshotInfo], last: Int, storeClose: PhaseTimings.StoreClose? = nil) -> [String] {
        let complete = snapshots.filter { $0.state == .complete }.prefix(last)
        guard !complete.isEmpty else { return ["Nessun backup completo da misurare."] }
        var closings: [String: Double] = [:]
        for close in snapshots.compactMap({ $0.manifest?.timings?.previousStoreClose }) + [storeClose].compactMap({ $0 }) {
            closings[close.snapshot] = close.seconds
        }
        var table = [["snapshot", "dest", "file", "copiati", "dati", "MB/s", "compr", "risparmio"]
            + columns.map(\.title) + ["totale"]]
        for info in complete {
            guard let manifest = info.manifest else { continue }
            let timings = manifest.timings
            var row = [info.name, kind(timings?.destination), "\(manifest.filesProcessed)", "\(manifest.filesCopied)",
                       BackupEngine.formatBytes(manifest.bytesCopied),
                       timings.flatMap { PhaseTimings.megabytesPerSecond(manifest.bytesCopied, $0[.copy]) }
                           .map { String(format: "%.1f", $0) } ?? "-",
                       compressionShare(manifest),
                       savings(manifest)]
            for (phase, _) in columns {
                let value = phase == .storeClose ? timings?[phase] ?? closings[info.name] : timings?[phase]
                row.append(value.map(duration) ?? "-")
            }
            row.append((timings?.totalSeconds ?? wallClock(manifest)).map(duration) ?? "-")
            table.append(row)
        }
        let widths = table[0].indices.map { column in table.map { $0[column].count }.max() ?? 0 }
        return table.map { row in
            row.enumerated().map { index, cell in
                let padding = String(repeating: " ", count: widths[index] - cell.count)
                return index < 2 ? cell + padding : padding + cell
            }.joined(separator: "  ")
        } + ["", "Tempi in secondi. * la scansione avviene durante la copia: è già dentro \"copia\".",
             "compr = parte del lavoro di copia spesa sui file da comprimere, lettura e scrittura comprese; - = non misurato."]
    }

    private static func kind(_ destination: String?) -> String {
        switch destination {
        case "nas": return "NAS"
        case "encrypted": return "cifrato"
        case "disk": return "disco"
        default: return "-"
        }
    }

    private static func compressionShare(_ manifest: SnapshotManifest) -> String {
        guard let compression = manifest.compression, let workers = manifest.timings?.copyWorkerSeconds, workers > 0 else { return "-" }
        return String(format: "%.0f%%", min(1, compression.seconds / workers) * 100)
    }

    private static func savings(_ manifest: SnapshotManifest) -> String {
        guard manifest.compression != nil || manifest.applicationCompression != nil else { return "-" }
        return BackupEngine.formatBytes((manifest.compression?.savedBytes ?? 0) + (manifest.applicationCompression?.savedBytes ?? 0))
    }

    private static func duration(_ seconds: Double) -> String { String(format: seconds < 10 ? "%.1f" : "%.0f", seconds) }

    private static func wallClock(_ manifest: SnapshotManifest) -> Double? {
        let parser = ISO8601DateFormatter()
        guard let start = parser.date(from: manifest.startedAt), let end = parser.date(from: manifest.finishedAt), end >= start else { return nil }
        return end.timeIntervalSince(start)
    }
}

/// `measure-compression <folder>`: each file copied twice, as usual and compressed (the second
/// time it is read from memory), to compare space and time. The folder is only read; the copies go
/// to a temporary folder (or `--to`, e.g. the backup disk).
enum CompressionMeasure {
    struct Row {
        var files = 0
        var compressed = 0
        var logical: UInt64 = 0
        var plain: UInt64 = 0
        var stored: UInt64 = 0
        var copySeconds: Double = 0
        var compressSeconds: Double = 0
        var failures = 0
    }

    struct Result {
        var bySize: [(label: String, row: Row)]
        var byExtension: [(label: String, row: Row)]
        var total: Row
        var truncated: Bool
    }

    static let sizeClasses: [(label: String, below: UInt64)] = [
        ("< 4 KB", 4_097), ("4-8 KB", 8_193), ("8-16 KB", 16_385), ("16-64 KB", 65_537),
        ("64 KB-1 MB", 1_048_577), ("> 1 MB", .max),
    ]

    static func run(folder: URL, workspace: URL, limitBytes: UInt64) throws -> Result {
        guard FileCompression.isSupported(at: workspace.path) else {
            throw CLIHandler.err("Il disco di \(workspace.path) non supporta la compressione trasparente.")
        }
        let work = workspace.appendingPathComponent(".mb4d-measure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        var total = Row(), sizes: [Int: Row] = [:], extensions: [String: Row] = [:]
        var truncated = false
        guard let files = FileManager.default.enumerator(atPath: folder.path) else {
            throw CLIHandler.err("Cartella non leggibile: \(folder.path)")
        }
        while let relative = files.nextObject() as? String {
            let source = folder.appendingPathComponent(relative).path
            var info = stat()
            // Regular files present on this Mac only: nothing is downloaded from the cloud.
            guard lstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG, !CoverageAuditor.isCloudOnly(source) else { continue }
            let size = UInt64(max(0, info.st_size))
            if total.logical + size > limitBytes { truncated = true; continue }
            let name = (relative as NSString).lastPathComponent
            let target = work.appendingPathComponent(name).path
            var one = Row(files: 1, logical: size)
            let start = PhaseClock.now()
            do { try HardLinker.copyFile(from: source, to: target) } catch { continue }
            defer { unlink(target) }
            one.copySeconds = PhaseClock.now() - start
            one.plain = (size + 4_095) / 4_096 * 4_096
            one.stored = one.plain
            unlink(target)
            let attempted = PhaseClock.now()
            do {
                if let saved = try FileCompression.copy(from: source, to: target) { one.compressed = 1; one.stored = saved.storedBytes }
            } catch { one.failures = 1 }
            one.compressSeconds = PhaseClock.now() - attempted
            let group = sizeClasses.firstIndex { size < $0.below } ?? sizeClasses.count - 1
            let ext = (name as NSString).pathExtension.lowercased()
            add(one, to: &total)
            add(one, to: &sizes[group, default: Row()])
            add(one, to: &extensions[ext.isEmpty ? "(nessuna)" : ext, default: Row()])
        }
        return Result(bySize: sizeClasses.indices.compactMap { i in sizes[i].map { (sizeClasses[i].label, $0) } },
                      byExtension: extensions.sorted { $0.value.logical > $1.value.logical }.prefix(15).map { ($0.key, $0.value) },
                      total: total, truncated: truncated)
    }

    private static func add(_ one: Row, to row: inout Row) {
        row.files += one.files; row.compressed += one.compressed; row.logical += one.logical
        row.plain += one.plain; row.stored += one.stored; row.failures += one.failures
        row.copySeconds += one.copySeconds; row.compressSeconds += one.compressSeconds
    }

    static func lines(_ result: Result) -> [String] {
        func pad(_ text: String, _ width: Int) -> String { String(repeating: " ", count: max(0, width - text.count)) + text }
        func line(_ label: String, _ row: Row) -> String {
            let megabytes = Double(row.logical) / 1_048_576
            let kept = row.plain > 0 ? String(format: "%.0f%%", Double(row.stored) / Double(row.plain) * 100) : "-"
            let cells = ["\(row.files)", "\(row.compressed)", BackupEngine.formatBytes(row.plain), BackupEngine.formatBytes(row.stored), kept,
                         String(format: "%.1f", megabytes > 0 ? row.copySeconds * 1000 / megabytes : 0),
                         String(format: "%.1f", megabytes > 0 ? row.compressSeconds * 1000 / megabytes : 0)]
            return label.padding(toLength: 12, withPad: " ", startingAt: 0) + cells.map { pad($0, 11) }.joined()
        }
        let head = "".padding(toLength: 12, withPad: " ", startingAt: 0)
            + ["file", "compressi", "prima", "dopo", "resta", "copia ms/MB", "compr ms/MB"].map { pad($0, 11) }.joined(separator: "")
        var out = [head] + result.bySize.map { line($0.label, $0.row) } + [line("TOTALE", result.total), "", "Per tipo (i più grandi):"]
        out += result.byExtension.map { line($0.label, $0.row) }
        if result.total.failures > 0 { out.append("Non compressi per errore: \(result.total.failures)") }
        if result.truncated { out.append("Campione limitato: alcuni file non sono stati misurati (--max-mb per cambiare il limite).") }
        return out
    }
}

extension CLIHandler {
    static func runPerf(subArgs: [String], configPath: String?) throws {
        guard let rows = PerfReport.rows(from: subArgs) else { throw err("Uso: perf [--last N]") }
        let (_, dest) = try destination(configPath)
        PerfReport.lines(snapshots: SnapshotCatalog.list(at: dest), last: rows, storeClose: StatusWriter().read()?.storeClose)
            .forEach { print($0) }
    }

    static func runMeasureCompression(subArgs: [String]) throws {
        let flags = Flags(subArgs, valued: ["--to", "--max-mb"])
        guard flags.positional.count == 1, flags.switches.isEmpty,
              let megabytes = UInt64(flags.values["--max-mb"] ?? "1024"), megabytes > 0, megabytes < 1_048_576 else {
            throw err("Uso: measure-compression <cartella> [--to <cartella>] [--max-mb N]")
        }
        let workspace = flags.values["--to"].map { URL(fileURLWithPath: expandPath($0)) } ?? FileManager.default.temporaryDirectory
        CompressionMeasure.lines(try CompressionMeasure.run(folder: URL(fileURLWithPath: expandPath(flags.positional[0])),
                                                            workspace: workspace, limitBytes: megabytes * 1_048_576))
            .forEach { print($0) }
    }
}
