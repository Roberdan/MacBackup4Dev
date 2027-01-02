import Foundation

/// Whether the Mac backup saves the copy of a site, with the settings given.
enum WebsiteProtection: Equatable {
    case saved, missing, declined, excluded

    init(_ archive: WebsiteArchive, in config: Config, home: String) {
        let path = archive.current.path
        func holds(_ folder: String) -> Bool {
            let folder = ConfigDiscovery.expand(folder, home: home)
            return path == folder || path.hasPrefix(folder + "/")
        }
        if ExcludeFilter(patterns: config.exclude.patterns).isExcluded(relativePath: archive.relativePath(home: home)) {
            self = .excluded
        } else if config.source.paths.contains(where: holds) {
            self = .saved
        } else {
            self = config.coverage.ignore.contains(where: holds) ? .declined : .missing
        }
    }
}

extension WebsiteArchive {
    /// Where the copy is inside a snapshot: the same rule as the backup engine.
    func relativePath(home: String) -> String {
        let path = current.path
        return path.hasPrefix(home + "/") ? String(path.dropFirst(home.count + 1)) : String(path.drop { $0 == "/" })
    }
}

/// One row of "Siti web": what is saved of a site and what is happening to it.
struct WebsiteOverview: Identifiable, Equatable {
    struct Copy: Equatable {
        var isComplete: Bool
        /// The last time the whole site was read; for a partial copy, when it ended.
        var date: Date
        /// Later than `date` when only a part was read again.
        var updated: Date
        var pages: Int
        var files: Int
        var bytes: Int64
        var warnings: [String]
        var failures: [String]
    }

    enum Activity: Equatable {
        case none
        /// `until`: the site asked to wait.
        case reading(done: Int, queued: Int, until: Date?)
        /// The pages are read; files of the site and pictures are left.
        case finishing
        case waitingForBackup
        /// Complete, but a Mac backup ran for too long: the next run only puts it in place.
        case ready
        case paused(done: Int, queued: Int, reason: String?, byUser: Bool)
        case dropRefused(previous: Int, found: Int)
    }

    var name: String
    var address: String
    /// Why this section of the settings cannot be used.
    var problem: String?
    var schedule = WebsiteSchedule.manual
    var copy: Copy?
    var activity = Activity.none
    var isRunning = false
    /// The process that is copying.
    var owner: Int32?
    var retryAt: Date?
    var protection = WebsiteProtection.missing
    /// The settings imported by hand, if any.
    var panel: WebsitePanel?
    var isPanelDamaged = false
    /// The Mac backup goes to a disk anybody can read.
    var isBackupPlain = false
    /// Why the last run started by the app failed.
    var lastError: String?

    var id: String { name }

    // MARK: - Words

    static func date(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.abbreviated).year().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
            .locale(Locale(identifier: "it_IT")))
    }

    private static func count(_ value: Int, _ one: String, _ many: String) -> String {
        value == 1 ? "1 \(one)" : "\(Fmt.formatFileCount(UInt64(max(0, value)))) \(many)"
    }

    var copyText: String {
        guard let copy else { return "Nessuna copia" }
        guard copy.isComplete else { return "Solo una copia parziale del \(Self.date(copy.date))" }
        return "Ultima copia completa: \(Self.date(copy.date))"
            + (copy.updated > copy.date ? ", aggiornata in parte il \(Self.date(copy.updated))" : "")
    }

    var countsText: String? {
        copy.map {
            "\(Self.count($0.pages, "pagina", "pagine")) · \(Self.count($0.files, "file", "file")) · \(Fmt.formatBytes(UInt64(max(0, $0.bytes))))"
        }
    }

    /// Pages answering 404 are ordinary on an old site: said, never an alarm.
    var warningsText: String? {
        guard let copy else { return nil }
        var parts: [String] = []
        if !copy.warnings.isEmpty { parts.append(Self.count(copy.warnings.count, "avviso", "avvisi")) }
        if !copy.failures.isEmpty { parts.append(Self.count(copy.failures.count, "indirizzo non letto", "indirizzi non letti")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var activityText: String? {
        func read(_ done: Int, _ queued: Int) -> String { "\(Self.count(done, "indirizzo letto", "indirizzi letti")), \(Fmt.formatFileCount(UInt64(max(0, queued)))) in coda" }
        switch activity {
        case .none: return isRunning ? "Copia in partenza…" : nil
        case .reading(let done, let queued, let until):
            let wait: String = until.map { ". Il sito chiede di aspettare fino al \(Self.date($0))" } ?? ""
            return "Copia in corso: \(read(done, queued))\(wait)"
        case .finishing: return "Copia in corso: pagine lette, preparo file e immagini"
        case .waitingForBackup: return "Copia pronta: aspetta la fine del backup del Mac"
        case .ready: return "Copia pronta, non ancora al suo posto: premi «Riprendi»"
        case .paused(let done, let queued, let reason, let byUser):
            return (byUser ? "Sospesa da te" : reason ?? "Copia interrotta") + " (\(read(done, queued)))"
        case .dropRefused(let previous, let found):
            return "Trovate \(found) pagine invece di \(previous): ho tenuto la copia precedente"
        }
    }

    var protectionText: String? {
        guard copy?.isComplete == true else { return nil }
        switch protection {
        case .saved: return "Entra nel backup del Mac"
        case .missing: return "Non entra nel backup del Mac: aggiungila da «Scegli cartelle»"
        case .declined: return "Non entra nel backup del Mac, come hai scelto in «Scegli cartelle»"
        case .excluded: return "Non entra nel backup del Mac: una tua esclusione la lascia fuori"
        }
    }

    /// Never "complete": nobody can check them against the site.
    var panelText: String {
        if let panel { return panel.summary.prefix(1).uppercased() + panel.summary.dropFirst() }
        return isPanelDamaged ? "L'elenco è rovinato: importale di nuovo"
            : "Non importate: non sono pubbliche. Si raccolgono a mano e si aggiungono dal Terminale con «website import-panel»"
    }

    var canResume: Bool {
        guard !isRunning else { return false }
        switch activity {
        case .paused, .ready: return true
        default: return false
        }
    }

    /// What asks for the user. A copy that is simply old is late only with an automatic schedule.
    func needsAttention(now: Date) -> Bool {
        if problem != nil || lastError != nil { return true }
        if case .dropRefused = activity, !isRunning { return true }
        if case .paused(_, _, _, false) = activity, !isRunning { return true }
        guard let copy, copy.isComplete else { return false }
        return protection == .missing || protection == .excluded
            || schedule.interval.map { now.timeIntervalSince(copy.date) > 2 * $0 } == true
    }
}

extension WebsiteSchedule {
    /// Nil: only when asked.
    var interval: TimeInterval? {
        switch self {
        case .manual: return nil
        case .daily: return 86_400
        case .weekly: return 7 * 86_400
        case .monthly: return 31 * 86_400
        }
    }
}

/// Reads the state of every site from its folder. The files may be megabytes: never on the main
/// thread, and only when they changed.
final class WebsiteOverviewReader {
    private struct Stamp: Equatable { var inode: UInt64; var size: Int64; var seconds: Int; var nanoseconds: Int }
    private struct Progress { var activity: WebsiteOverview.Activity; var running: WebsiteOverview.Activity; var retryAt: Date? }
    private var copies: [String: (stamp: Stamp, value: WebsiteOverview.Copy?)] = [:]
    private var panels: [String: (stamp: Stamp, value: WebsitePanel?)] = [:]
    private var crawls: [String: (stamp: Stamp, value: Progress?)] = [:]

    func read(_ config: Config, home: String, now: Date) -> [WebsiteOverview] {
        var seen: [String: String] = [:]
        return config.websites.map { website in
            var row = WebsiteOverview(name: website.name, address: website.url)
            do {
                let site = try website.site()
                if let other = seen[site.siteID] { throw WebsiteSiteError.duplicate(site.name, other) }
                seen[site.siteID] = site.name
                let archive = try WebsiteArchive(siteID: site.siteID, root: WebsiteArchive.root(home: home))
                row.schedule = site.enabled ? site.schedule : .manual
                row.owner = archive.owner
                row.isRunning = row.owner != nil || archive.isInUse
                row.copy = cached(archive.current.appendingPathComponent(WebsiteLayout.manifest), &copies) { _ in
                    archive.currentManifest().map(Self.copy)
                }
                row.protection = WebsiteProtection(archive, in: config, home: home)
                row.panel = cached(WebsitePanel.file(in: archive.current), &panels) { _ in WebsitePanel.read(in: archive.current) }
                row.isPanelDamaged = row.panel == nil && WebsitePanel.isFolder(archive.current.appendingPathComponent(WebsiteLayout.panel).path)
                row.isBackupPlain = !config.savesEncrypted
                if let crawl = cached(archive.staging.appendingPathComponent(WebsiteLayout.progress), &crawls, { _ in
                    archive.savedProgress().map(Self.progress)
                }) {
                    row.retryAt = crawl.retryAt.flatMap { $0 > now ? $0 : nil }
                    row.activity = row.isRunning ? crawl.running : crawl.activity
                    if case .paused(let done, let queued, let reason, _) = row.activity {
                        row.activity = .paused(done: done, queued: queued, reason: reason, byUser: archive.isPausedByUser)
                    } else if case .reading(let done, let queued, _) = row.activity {
                        row.activity = .reading(done: done, queued: queued, until: row.retryAt)
                    }
                }
            } catch { row.problem = error.localizedDescription }
            return row
        }
    }

    private func cached<T>(_ file: URL, _ cache: inout [String: (stamp: Stamp, value: T?)], _ read: (URL) -> T?) -> T? {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { cache[file.path] = nil; return nil }
        let stamp = Stamp(inode: info.st_ino, size: info.st_size, seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
        if let known = cache[file.path], known.stamp == stamp { return known.value }
        let value = autoreleasepool { read(file) }
        cache[file.path] = (stamp, value)
        return value
    }

    private static func copy(_ manifest: WebsiteManifest) -> WebsiteOverview.Copy {
        .init(isComplete: manifest.complete, date: manifest.complete ? manifest.wholeCrawlAt ?? manifest.finishedAt : manifest.finishedAt,
              updated: manifest.finishedAt, pages: manifest.pages, files: manifest.assets, bytes: manifest.bytes,
              warnings: manifest.warnings ?? [], failures: (manifest.failures ?? []).map { "\($0.url) (\($0.reason))" })
    }

    private static func progress(_ progress: WebsiteProgress) -> Progress {
        let done = progress.done.count, queued = progress.queue.count
        let isRead = progress.crawl.isSeeded && progress.queue.isEmpty && progress.crawl.areKnownPagesQueued
        let running: WebsiteOverview.Activity = progress.readyToSwap ? .waitingForBackup
            : isRead ? .finishing : .reading(done: done, queued: queued, until: nil)
        let idle: WebsiteOverview.Activity = progress.refusedDrop.map { .dropRefused(previous: $0.previous, found: $0.found) }
            ?? (progress.readyToSwap ? .ready : .paused(done: done, queued: queued, reason: progress.crawl.pause, byUser: false))
        return Progress(activity: idle, running: running, retryAt: progress.retryAt)
    }
}

/// An automatic copy that could not start (on battery, Mac asleep or off) is done by the menu app as soon
/// as it can: on wall power, nothing else running, one start every half hour at most.
struct WebsiteCatchUp {
    static let pause: TimeInterval = 1800
    /// A site that did not answer is not asked again at every half hour.
    static let pausePerSite: TimeInterval = 6 * 3600
    private static let margin: TimeInterval = 2 * 3600

    private var lastStart: Date?
    private var starts: [String: Date] = [:]

    /// Never the first copy: it starts when the user asks or at the scheduled time, not minutes after
    /// a site is added. Nor one the user suspended, or whose pages dropped: that is a question for them.
    static func isOverdue(_ site: WebsiteOverview, now: Date) -> Bool {
        guard site.problem == nil, !site.isRunning, site.retryAt == nil, let interval = site.schedule.interval,
              let copy = site.copy, copy.isComplete, now.timeIntervalSince(copy.date) > interval + margin else { return false }
        switch site.activity {
        case .dropRefused, .paused(_, _, _, byUser: true): return false
        default: return true
        }
    }

    /// The site to copy now, if any; it counts as started.
    mutating func next(_ sites: [WebsiteOverview], isOn: Bool, isIdle: Bool, power: () -> PowerSource, now: Date) -> String? {
        guard isOn, isIdle, !sites.contains(where: \.isRunning),
              lastStart.map({ now.timeIntervalSince($0) >= Self.pause }) ?? true else { return nil }
        let due = sites.filter { site in
            Self.isOverdue(site, now: now) && (starts[site.name].map { now.timeIntervalSince($0) >= Self.pausePerSite } ?? true)
        }
        guard let site = due.min(by: { $0.copy!.date < $1.copy!.date }),
              PowerGate.scheduledBackupAllowed(reader: power) else { return nil }
        lastStart = now
        starts[site.name] = now
        return site.name
    }
}
