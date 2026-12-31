import Foundation

/// The launchd job that copies the websites, separate from the one of the Mac backup: neither can
/// delay, stop or reschedule the other.
struct WebsiteAgent {
    static let label = AppIdentity.launchAgentLabel + ".websites"

    let path: URL
    let logs: URL
    var launchctl: ScheduleManager.LaunchctlRunner = { ScheduleManager.runLaunchctl(arguments: $0) }

    init(home: String) {
        path = URL(fileURLWithPath: home + "/Library/LaunchAgents/\(Self.label).plist")
        logs = URL(fileURLWithPath: home + "/.local/share/macbackup4dev")
    }

    /// One job serves every site, so it starts as often as the most frequent one asks. Nil: nobody asks.
    static func cadence(of sites: [WebsiteSite]) -> WebsiteSchedule? {
        let wanted = Set(sites.filter(\.enabled).map(\.schedule))
        return [.daily, .weekly, .monthly].first(where: wanted.contains)
    }

    /// Days since the last whole crawl after which a site that wants to be read less often than the
    /// job starts is due. Half a day short: the crawl ends hours after the job that began it.
    static func minimumDays(_ schedule: WebsiteSchedule) -> Double {
        switch schedule {
        case .manual: return .infinity
        case .daily: return 0
        case .weekly: return 6.5
        case .monthly: return 27.5
        }
    }

    /// At three in the morning; at the next wake if the Mac is asleep. Not at load: logging in or
    /// switching this on must not send anybody hours of requests.
    func plist(_ cadence: WebsiteSchedule) -> String {
        let day: String
        switch cadence {
        case .weekly: day = "<key>Weekday</key><integer>0</integer>"
        case .monthly: day = "<key>Day</key><integer>1</integer>"
        case .daily, .manual: day = ""
        }
        return ScheduleManager.plist(
            label: Self.label, arguments: ["website", "backup", "--scheduled"], runAtLoad: false,
            log: logs.appendingPathComponent("website.log"), errorLog: logs.appendingPathComponent("website-error.log"),
            schedule: """
            <key>StartCalendarInterval</key>
            <dict>\(day)<key>Hour</key><integer>3</integer><key>Minute</key><integer>0</integer></dict>
            """)
    }

    func install(_ cadence: WebsiteSchedule) throws {
        try ScheduleManager.installSchedule(plistContent: plist(cadence), path: path, logDirectory: logs, launchctl: launchctl) {
            // Replacing the job would stop the crawl it is running.
            guard try !ScheduleManager.scheduleJobIsRunning(label: Self.label, launchctl: launchctl) else {
                throw WebsiteArchiveError.inUse
            }
        }
    }

    /// A crawl in progress is asked to stop, and saves where it was.
    func remove() throws { try ScheduleManager.removeSchedule(path: path, launchctl: launchctl) }

    /// Makes the job match what the sites ask. Nothing is touched when it already does.
    func sync(with sites: [WebsiteSite]) throws {
        let current = installed()
        guard let wanted = Self.cadence(of: sites) else {
            guard current != nil else { return }
            guard try !ScheduleManager.scheduleJobIsRunning(label: Self.label, launchctl: launchctl) else { throw WebsiteArchiveError.inUse }
            return try remove()
        }
        if current?.cadence != wanted || current?.isLoaded != true { try install(wanted) }
    }

    /// After the app was replaced launchd may refuse a job it still lists: register it again, as
    /// `ScheduleManager` does for the Mac backup. A copy in progress is never stopped for this.
    func refreshRegistration(for sites: [WebsiteSite]) throws -> ScheduleRegistrationRefresher.Outcome {
        guard FileManager.default.fileExists(atPath: path.path) else { return .notNeeded }
        do {
            guard let wanted = Self.cadence(of: sites) else { try sync(with: sites); return .refreshed }
            try install(wanted)
            Log.info("Website schedule registration refreshed")
            return .refreshed
        } catch WebsiteArchiveError.inUse {
            return .deferred
        }
    }

    static let refreshFailureMessage = "La copia automatica dei siti potrebbe non partire dopo l'aggiornamento dell'app. "
        + "Apri «Siti web» dal menu di MacBackup4Dev e premi «Attiva»."

    /// Nil when off. The file alone is not enough: launchd may not have loaded it.
    func installed() -> (cadence: WebsiteSchedule, isLoaded: Bool)? {
        installedCadence.map { ($0, launchctl(["list", Self.label]).status == 0) }
    }

    /// What the job file says, without asking launchd.
    var installedCadence: WebsiteSchedule? {
        guard let plist = NSDictionary(contentsOf: path), let start = plist["StartCalendarInterval"] as? [String: Int] else { return nil }
        return start["Weekday"] != nil ? .weekly : start["Day"] != nil ? .monthly : .daily
    }
}
