import Foundation

enum EjectionPhase: Equatable {
    case closingStore, ejecting, succeeded, failed(String)

    var isBusy: Bool {
        switch self {
        case .closingStore, .ejecting: return true
        case .succeeded, .failed: return false
        }
    }
}

struct EjectionFeedback {
    let disk: URL
    var phase: EjectionPhase

    var title: String {
        switch phase {
        case .closingStore: return "Chiusura del backup cifrato…"
        case .ejecting: return "Espulsione del disco…"
        case .succeeded: return "Disco espulso"
        case .failed: return "Disco non espulso"
        }
    }

    var detail: String {
        switch phase {
        case .closingStore, .ejecting: return "\(disk.lastPathComponent) · Non scollegare il disco."
        case .succeeded: return "\(disk.lastPathComponent) · Puoi scollegare il disco."
        case .failed(let reason): return reason
        }
    }
}

/// The command boundary is injectable so tests never eject a user's disk.
enum DiskEjection {
    static func run(
        disk: URL,
        store: EncryptedStore.Setup?,
        closeStore: (EncryptedStore.Setup, Bool) -> EncryptedStore.CloseResult = { EncryptedStore.closeReporting($0, force: $1) },
        isStoreOpen: (EncryptedStore.Setup) -> Bool = { EncryptedStore.isOpen($0) },
        diskutil: ([String]) -> Shell.Result = { runDiskutil($0) },
        processesUsing: (String) -> String,
        isMounted: (String) -> Bool = BackupEngine.isVolumeReallyMounted,
        backupRunning: (EncryptedStore.Setup?) -> Bool = { backupLockIsLive($0) },
        flush: () -> Void = { _ = Shell.run("/bin/sync", [], timeout: 120) },
        storeOnly: Bool = false,
        network: Bool = false,
        progress: (EjectionPhase) -> Void
    ) -> EjectionPhase {
        let indexers: Set<String> = ["mds", "mds_stores", "mdworker_shared", "fseventsd",
                                     "wdavdaemon", "wdavdaemon_enterprise", "wdavdaemon_unprivileged"]
        func onlyIndexers(_ holders: String) -> Bool {
            let names = holders.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            return !names.isEmpty && names.allSatisfy { indexers.contains($0) }
        }
        // Defender only reads what was written and never lets go (measured 2026-10-11: macOS
        // names dlp_agent or, sometimes, its parent wdavdaemon_enterprise). Forcing is allowed
        // for Defender alone: macOS must name it, no other holder may be visible and no backup
        // may be running.
        let defender: Set<String> = ["dlp_agent", "wdavdaemon", "wdavdaemon_enterprise", "wdavdaemon_unprivileged"]
        func onlyDLP(_ reason: String, _ holders: String) -> Bool {
            dissentingExecutable(in: reason).map(defender.contains) == true && (holders.isEmpty || onlyIndexers(holders))
                && !backupRunning(store)
        }
        if let store {
            progress(.closingStore)
            var result = closeStore(store, false)
            if !result.isClosed {
                let holders = processesUsing(store.mountPoint)
                if case .failed(let error) = result, onlyDLP(error, holders) {
                    flush()
                    result = closeStore(store, false)
                    if !result.isClosed { result = closeStore(store, true) }
                } else if onlyIndexers(holders) {
                    result = closeStore(store, true)
                }
                if isStoreOpen(store) {
                    let reason: String
                    if case .failed(let error) = result { reason = error }
                    else { reason = "Il volume risulta ancora montato." }
                    return .failed("Non riesco a chiudere il volume cifrato.\n\(explain(reason, holders: holders))\nNon scollegare il disco.")
                }
            }
        }
        if storeOnly { return .succeeded }
        progress(.ejecting)
        // A NAS shared folder has no disk to eject: it is unmounted.
        var result = diskutil(network ? ["unmount", disk.path] : ["eject", disk.path])
        var holders = ""
        if !result.ok {
            holders = processesUsing(disk.path)
            if onlyIndexers(holders) || onlyDLP(result.failureReason, holders) {
                flush()
                result = diskutil(["unmount", "force", disk.path])
            }
        }
        if result.ok && !isMounted(disk.path) { return .succeeded }
        let reason = result.ok
            ? "macOS ha terminato il comando, ma il volume risulta ancora montato."
            : result.failureReason
        return .failed("Non riesco a espellere \(disk.lastPathComponent).\n\(explain(reason, holders: holders))\nNon scollegare il disco.")
    }

    /// What the user reads after a refusal: the process macOS itself named (and, for
    /// Defender's data-loss prevention, what to do), otherwise the raw system reason.
    /// Measured 2026-10-11: dlp_agent keeps any external volume busy a few seconds after
    /// files are written to it, on throwaway images too, and does not let go.
    static func explain(_ reason: String, holders: String) -> String {
        if let who = dissenter(in: reason) {
            var text = "macOS dice che lo sta usando \(who)."
            if who.hasPrefix("Microsoft Defender") {
                text += " È la protezione dati aziendale (DLP). "
                    + "Non è un errore del backup. Per scollegare senza rischi spegni il Mac."
            }
            return text
        }
        return reason + "\n" + (holders.isEmpty ? "Nessun processo identificato." : "Processi rilevati: \(holders).")
    }

    /// The executable name in diskutil's "dissented by PID n (/path/to/executable)".
    static func dissentingExecutable(in text: String) -> String? {
        guard let match = text.range(of: #"dissented by PID [0-9]+ \([^)\n]*\)"#, options: .regularExpression) else { return nil }
        let inner = text[match].drop { $0 != "(" }.dropFirst().dropLast()
        return inner.split(separator: "/").last.map(String.init)
    }

    /// A backup holds `rustymacbackup.lock` with its live PID. Without a store the
    /// destination is unknown here: answer "running", so nothing is forced.
    static func backupLockIsLive(_ store: EncryptedStore.Setup?) -> Bool {
        guard let store else { return true }
        let lock = store.destination + "/rustymacbackup.lock"
        guard FileManager.default.fileExists(atPath: lock) else { return false }
        guard let text = try? String(contentsOfFile: lock, encoding: .utf8),
              let pid = Int32(text.split(separator: "\n").first?.trimmingCharacters(in: .whitespaces) ?? "") else { return true }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    /// The process macOS names when it refuses an unmount, from diskutil's
    /// "… dissented by PID 14647 (/Applications/Microsoft Defender.app/…/dlp_agent)" →
    /// "Microsoft Defender (dlp_agent, PID 14647)". Only what the system said, never a guess:
    /// lsof run as the user does not see processes of other users (security agents).
    static func dissenter(in text: String) -> String? {
        guard let match = text.range(of: #"dissented by PID [0-9]+( \([^)\n]*\))?"#, options: .regularExpression) else { return nil }
        let found = text[match]
        let pid = found.dropFirst("dissented by PID ".count).prefix { $0.isNumber }
        guard let open = found.firstIndex(of: "(") else { return "PID \(pid)" }
        let path = String(found[found.index(after: open)...].dropLast())
        let parts = path.split(separator: "/").map(String.init)
        guard let executable = parts.last, !executable.isEmpty else { return "PID \(pid)" }
        if let app = parts.first(where: { $0.hasSuffix(".app") }).map({ String($0.dropLast(4)) }), app != executable {
            return "\(app) (\(executable), PID \(pid))"
        }
        return "\(executable) (PID \(pid))"
    }

    static func runDiskutil(
        _ arguments: [String],
        runCommand: (String, [String], TimeInterval) -> Shell.Result = { Shell.run($0, $1, timeout: $2) }
    ) -> Shell.Result {
        runCommand("/usr/sbin/diskutil", arguments, 120)
    }
}
