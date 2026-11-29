import Foundation

/// The one question the menu answers first: "am I protected, and since when?"
/// Built from the snapshot manifests, outside the view layer (disk I/O never happens
/// while SwiftUI renders).
struct ProtectionSummary: Equatable {
    enum Level: Equatable { case protected, attention, unprotected }
    enum DayMark: Equatable { case complete, incomplete, none }

    var level: Level
    var headline: String
    var detail: String
    var lastComplete: String?          // snapshot name
    var lastCompleteDate: Date?
    var latestIsIncomplete: Bool
    var latestReasons: [String]
    var looksLikeNewMac: Bool
    var days: [DayMark]                // oldest → newest, 14 entries
    var reposWithSavedCommits: Int
    var databasesSaved: Int
    var filesInLastComplete: Int64? = nil
    var lastCompleteFinishedDate: Date? = nil

    /// What the summary needs of one snapshot. Kept on the Mac (`cachePath`) so the menu still
    /// knows "protected since when" while a NAS destination is disconnected between backups.
    struct Brief: Codable, Equatable {
        var name: String
        var timestamp: Date
        var state: SnapshotState
        var reasons: [String]
        var shrink: Bool
        var repos: Int
        var databases: Int
        var files: Int64?
        var finishedAt: String?
    }

    static func briefs(destination: URL) -> [Brief] {
        SnapshotCatalog.list(at: destination).map { info in
            Brief(name: info.name, timestamp: info.timestamp, state: info.state,
                  reasons: info.manifest?.incompleteReasons ?? [], shrink: info.manifest?.shrinkWarning != nil,
                  repos: info.manifest?.git.filter { $0.bundle != nil }.count ?? 0,
                  databases: info.manifest?.databases.reduce(0) { $0 + $1.savedDatabaseCount } ?? 0,
                  files: info.manifest?.filesProcessed, finishedAt: info.manifest?.finishedAt)
        }
    }

    static var cachePath: String { EncryptedStore.stateDirectory + "/protection.json" }

    /// Newest first; only what the summary reads (the newest complete one and two weeks).
    static func saveCache(_ briefs: [Brief], now: Date = Date(), path: String = cachePath) {
        let cutoff = now.addingTimeInterval(-15 * 86_400)
        let complete = briefs.first { $0.state == .complete }
        let kept = briefs.filter { $0.timestamp >= cutoff || $0.name == complete?.name }
        guard let data = try? JSONEncoder().encode(kept) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    static func cachedBriefs(path: String = cachePath) -> [Brief]? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode([Brief].self, from: data)
    }

    static func build(destination: URL, now: Date = Date(), staleAfter: TimeInterval = 36 * 3600) -> ProtectionSummary {
        build(briefs: briefs(destination: destination), now: now, staleAfter: staleAfter)
    }

    static func build(briefs all: [Brief], now: Date = Date(), staleAfter: TimeInterval = 36 * 3600) -> ProtectionSummary {
        let complete = all.first { $0.state == .complete }
        let latest = all.first
        let cal = Calendar.current

        var days: [DayMark] = []
        for offset in (0..<14).reversed() {
            guard let day = cal.date(byAdding: .day, value: -offset, to: now) else { continue }
            let same = all.filter { cal.isDate($0.timestamp, inSameDayAs: day) }
            if same.contains(where: { $0.state == .complete }) { days.append(.complete) }
            else if same.contains(where: { $0.state == .incomplete }) { days.append(.incomplete) }
            else if same.contains(where: { $0.state == .unverified }) { days.append(.complete) }
            else { days.append(.none) }
        }

        var s = ProtectionSummary(level: .unprotected, headline: "", detail: "", lastComplete: complete?.name,
                                  lastCompleteDate: complete?.timestamp,
                                  latestIsIncomplete: latest?.state == .incomplete,
                                  latestReasons: latest?.reasons ?? [],
                                  looksLikeNewMac: latest?.shrink == true,
                                  days: days,
                                  reposWithSavedCommits: complete?.repos ?? 0,
                                  databasesSaved: complete?.databases ?? 0,
                                  filesInLastComplete: complete?.files)
        if let finishedAt = complete?.finishedAt {
            s.lastCompleteFinishedDate = ISO8601DateFormatter().date(from: finishedAt)
        }

        if s.looksLikeNewMac {
            s.level = .unprotected
            s.headline = "Questo Mac sembra nuovo"
            s.detail = "Ha molti meno file dell'ultimo backup completo. Pulizia in pausa: niente viene cancellato."
            return s
        }
        if let complete {
            let age = now.timeIntervalSince(complete.timestamp)
            s.detail = Self.dateLabel(complete.timestamp) + " · 0 errori"
            if s.latestIsIncomplete {
                s.level = .attention
                s.headline = "Attenzione · ultimo completo \(Self.ago(age))"
                s.detail = "L'ultimo backup è incompleto: " + (s.latestReasons.first ?? "vedi i dettagli")
            } else if age > staleAfter {
                s.level = .attention
                s.headline = "Ultimo completo \(Self.ago(age))"
            } else {
                s.level = .protected
                s.headline = "Protetto · ultimo completo \(Self.ago(age))"
            }
            return s
        }
        if let unverified = all.first(where: { $0.state == .unverified }) {
            s.level = .attention
            s.headline = "Ultimo backup \(Self.ago(now.timeIntervalSince(unverified.timestamp))), non verificato"
            s.detail = "Creato da una versione precedente: non so se è completo. Il prossimo backup lo verifica."
            return s
        }
        s.headline = all.isEmpty ? "Nessun backup" : "Nessun backup completo"
        s.detail = all.isEmpty ? "Avvia il primo backup." : (s.latestReasons.first ?? "Gli ultimi backup sono incompleti.")
        return s
    }

    static func ago(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        if minutes < 2 { return "adesso" }
        if minutes < 60 { return "\(minutes) minuti fa" }
        let hours = minutes / 60
        if hours < 24 { return hours == 1 ? "1 ora fa" : "\(hours) ore fa" }
        let days = hours / 24
        return days == 1 ? "ieri" : "\(days) giorni fa"
    }

    static func dateLabel(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "it_IT")
        f.dateFormat = Calendar.current.isDateInToday(date) ? "'oggi' HH:mm" : "d MMM HH:mm"
        return f.string(from: date)
    }
}
