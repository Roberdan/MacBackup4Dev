import Darwin
import Foundation

/// The model behind "Siti web", on a temporary home: no process starts, launchd is a closure, everything
/// runs at once on this thread.
final class WebsiteUITests {
    private final class Window {
        let box: SafetyTests.Sandbox
        let config: URL
        var launches: [[String]] = []
        var endings: [(Int32, String) -> Void] = []
        var stopped: [Int32] = []
        var launchctl: [[String]] = []
        var isJobRunning = false
        var isJobLoaded = true
        var power = PowerSource.ac
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var isReplacingApp = false
        private(set) var model: WebsitesModel!

        init(_ sites: [WebsiteConfig]) throws {
            box = try SafetyTests().makeSandbox()
            config = box.root.appendingPathComponent("config.toml")
            var settings = SafetyTests().config(box, sources: ["data"])
            settings.websites = sites
            try settings.save(to: config)
            var environment = WebsitesModel.Environment()
            environment.config = config
            environment.home = box.home
            environment.agent = agent
            environment.launch = { [unowned self] arguments, ended in
                launches.append(arguments)
                endings.append(ended)
                return Int32(1000 + launches.count)
            }
            environment.stop = { [unowned self] in stopped.append($0) }
            environment.power = { [unowned self] in power }
            environment.now = { [unowned self] in now }
            environment.isReplacingApp = { [unowned self] in isReplacingApp }
            environment.background = { $0() }
            environment.main = { $0() }
            model = WebsitesModel(environment: environment)
        }

        var agent: WebsiteAgent {
            var agent = WebsiteAgent(home: box.home)
            agent.launchctl = { [unowned self] arguments in
                launchctl.append(arguments)
                guard arguments[0] == "list" else { return (0, "", "") }
                return (isJobLoaded ? 0 : 113, isJobRunning ? "\"PID\" = 7;" : "", isJobLoaded ? "" : "Could not find service")
            }
            return agent
        }

        var settings: Config { get throws { try Config.load(from: config) } }
        func change(_ body: (inout Config) -> Void) throws {
            var fresh = try settings
            body(&fresh)
            try fresh.save(to: config)
        }

        func archive(_ url: String) throws -> WebsiteArchive {
            try WebsiteArchive(siteID: WebsiteURL(url)!.id, root: WebsiteArchive.root(home: box.home))
        }

        func save(_ url: String, daysAgo: Double, complete: Bool = true, change: (inout WebsiteManifest) -> Void = { _ in }) throws {
            let site = try archive(url), date = now.addingTimeInterval(-daysAgo * 86_400)
            var manifest = WebsiteManifest(siteID: site.siteID, siteURL: url, generation: UUID().uuidString, startedAt: date, finishedAt: date,
                                           adapter: "generic", toolVersion: "9.9", complete: complete, pages: 1412, removedPages: 0, assets: 4530,
                                           files: ["index.json": .init(sha256: "0", size: 1_048_576)], wholeCrawlAt: complete ? date : nil)
            change(&manifest)
            try FileManager.default.createDirectory(at: site.current, withIntermediateDirectories: true)
            try WebsiteJSON.encode(manifest).write(to: site.current.appendingPathComponent("manifest.json"), options: .atomic)
        }

        func crawl(_ url: String, _ change: (inout WebsiteProgress) -> Void = { _ in }) throws {
            let site = try archive(url)
            var progress = WebsiteProgress(siteID: site.siteID, siteURL: url, startedAt: now)
            progress.crawl.isSeeded = true
            progress.done = ["a", "b"]
            progress.queue = ["https://example.com/3"]
            change(&progress)
            try FileManager.default.createDirectory(at: site.staging, withIntermediateDirectories: true)
            try WebsiteJSON.encode(progress).write(to: site.staging.appendingPathComponent(".progress.json"), options: .atomic)
        }

        func row(_ name: String = "demo") throws -> WebsiteOverview {
            model.refresh()
            guard let row = model.sites.first(where: { $0.name == name }) else { throw TestFailure.failed("no row \(name)") }
            return row
        }
    }

    private static let url = "https://example.com"
    private static let site = WebsiteConfig(name: "demo", url: url)

    private func withWindow(_ sites: [WebsiteConfig] = [WebsiteUITests.site], _ body: (Window) throws -> Void) throws {
        let window = try Window(sites)
        defer { SafetyTests().cleanup(window.box) }
        try body(window)
    }

    private func expectText(_ text: String?, _ parts: String...) throws {
        for part in parts { try expect(text?.contains(part) == true, "«\(part)» is missing from: \(text ?? "nil")") }
    }

    // MARK: - States

    func test_rowsSayWhatTheFilesSay() throws {
        let other = WebsiteConfig(name: "other", url: "https://example.org", schedule: "daily", enabled: false)
        try withWindow([Self.site, other, .init(name: "twin", url: "https://www.example.com/"), .init(name: "bad", url: "ftp://x")]) { window in
            try expectEqual(try window.row().copyText, "Nessuna copia", "never copied")
            try expectEqual(window.model.sites.map(\.name), ["demo", "other", "twin", "bad"], "every site, in order")
            try expectEqual(try window.row("other").schedule, .manual, "switched off in the settings")
            try expectText(try window.row("twin").problem, "stesso sito")
            try expectText(try window.row("bad").problem, "non valido")
            try expect(!FileManager.default.fileExists(atPath: WebsiteArchive.root(home: window.box.home).path), "looking makes no folder")

            try window.save(Self.url, daysAgo: 1, complete: false)
            try expectText(try window.row().copyText, "parziale")
            try expect(try window.row().protectionText == nil, "a partial copy is not a source")
            try window.save(Self.url, daysAgo: 1) {
                $0.warnings = ["w"]
                $0.failures = [.init(url: "https://example.com/x", reason: "404"), .init(url: "https://example.com/y", reason: "404")]
            }
            var row = try window.row()
            try expectText(row.copyText, "Ultima copia completa")
            try expectEqual(row.countsText, "1.412 pagine · 4.530 file · 1.0 MB", "counts")
            try expectEqual(row.warningsText, "1 avviso · 2 indirizzi non letti", "warnings")
            try expectText(row.protectionText, "Non entra nel backup")
            try window.change { $0.source.paths.append("~/Library/Application Support/MacBackup4Dev/Websites/\(WebsiteURL(Self.url)!.id)/current") }
            try expectText(try window.row().protectionText, "Entra nel backup")
            try expect(try window.row("other").copy == nil, "one site does not speak for another")

            try window.crawl(Self.url) { $0.crawl.pause = "Il sito chiede di rallentare" }
            row = try window.row()
            try expectText(row.activityText, "chiede di rallentare", "2 indirizzi letti, 1 in coda")
            try expect(row.canResume && !row.isRunning, "to be resumed")
            try window.archive(Self.url).setPausedByUser(true)
            try expectText(try window.row().activityText, "Sospesa da te")
            try window.crawl(Self.url) { $0.readyToSwap = true }
            try expectEqual(try window.row().activity, .ready, "postponed")
            try window.crawl(Self.url) { $0.refusedDrop = .init(previous: 9, found: 4) }
            try expectText(try window.row().activityText, "4 pagine invece di 9")
            try expect(try !window.row().canResume, "a refused copy is not resumed")

            let lock = try window.archive(Self.url).lock()
            defer { close(lock) }
            try window.crawl(Self.url)
            row = try window.row()
            try expectEqual(row.activity, .reading(done: 2, queued: 1, until: nil), "running")
            try expectEqual(row.owner, getpid(), "who copies")
            let until = window.now.addingTimeInterval(600)
            try window.crawl(Self.url) { $0.retryAt = until }
            try expectEqual(try window.row().activity, .reading(done: 2, queued: 1, until: until), "waiting for the site")
            try window.crawl(Self.url) { $0.queue = []; $0.crawl.areKnownPagesQueued = true }
            try expectEqual(try window.row().activity, .finishing, "files and pictures")
            try window.crawl(Self.url) { $0.readyToSwap = true }
            try expectEqual(try window.row().activity, .waitingForBackup, "waiting for the Mac backup")
        }
    }

    func test_onlySomeStatesAskForTheUser() throws {
        try withWindow([Self.site, .init(name: "other", url: "https://example.org")]) { window in
            let sources = ["https://example.com", "https://example.org"].map {
                "~/Library/Application Support/MacBackup4Dev/Websites/\(WebsiteURL($0)!.id)/current"
            }
            try window.change { $0.source.paths += sources }
            _ = try window.row()
            try expectNil(window.model.menuLine, "never copied is not an alarm")
            for url in [Self.url, "https://example.org"] {
                try window.save(url, daysAgo: 6) { $0.failures = [.init(url: "https://example.com/x", reason: "404")] }
            }
            try window.crawl(Self.url)
            try window.archive(Self.url).setPausedByUser(true)
            _ = try window.row()
            try expectNil(window.model.menuLine, "old links and the user's own pause are not alarms")

            try window.archive(Self.url).setPausedByUser(false)
            _ = try window.row()
            try expectText(window.model.menuLine, "«demo» richiede attenzione")
            window.now.addTimeInterval(15 * 86_400)
            _ = try window.row()
            try expectText(window.model.menuLine, "2 richiedono")
        }
    }

    // MARK: - Settings

    func test_addChecksAndContactsNobody() throws {
        try withWindow([]) { window in
            let model = window.model!
            for (url, name, part) in [("http://example.com", "", "https://"), ("https://", "", "non valido"), ("https://user@example.com", "", "non valido"),
                                      ("example.com", "a b", "Nome del sito"), ("example.com", "--name", "Nome del sito")] {
                model.draft = .init(url: url, name: name)
                model.add()
                try expectText(model.message, part)
                try expect(model.draft != nil, "the form stays with what was typed")
            }
            try expect(try window.settings.websites.isEmpty, "nothing written")

            model.draft = .init(url: " www.example.com ", schedule: .manual)
            model.add()
            try expect(model.draft == nil && model.message == nil, "added: \(model.message ?? "")")
            try expectEqual(try window.settings.websites, [.init(name: "example-com", url: "https://www.example.com", schedule: "manual")], "written")
            try expectNil(window.agent.installedCadence, "switched off means no job")
            model.draft = .init(url: "https://example.com/", name: "again")
            model.add()
            try expectText(model.message, "stesso sito")
            model.draft = .init(url: "example.org", name: "other", schedule: .daily)
            model.add()
            try expectEqual(try window.settings.websites.map(\.schedule), ["manual", "daily"], "two sites, each with its own")
            try expectEqual(window.agent.installedCadence, .daily, "the job follows")
            try expectEqual(model.sites.map(\.name), ["example-com", "other"], "both in the list")
            try expect(window.launches.isEmpty, "adding starts nothing")
        }
    }

    func test_removeKeepsTheCopyUnlessAsked() throws {
        try withWindow([Self.site, .init(name: "other", url: "https://example.org")]) { window in
            let model = window.model!
            let folders = try [Self.url, "https://example.org"].map { try window.archive($0).folder.path }
            try window.save(Self.url, daysAgo: 1)
            try window.save("https://example.org", daysAgo: 1)
            model.turnAutomaticOn()
            try expectEqual(window.agent.installedCadence, .weekly, "on")

            var lock = try window.archive(Self.url).lock()
            model.refresh()
            model.askToRemove("demo")
            model.remove()
            try expectText(model.message, "sospendila prima")
            close(lock)
            model.refresh()
            model.remove()
            try expectEqual(try window.settings.websites.map(\.name), ["other"], "removed")
            try expect(model.removing == nil && FileManager.default.fileExists(atPath: folders[0] + "/current/manifest.json"), "the copy stays")

            model.askToRemove("other")
            try expect(!model.deletesCopy, "never ticked beforehand")
            model.deletesCopy = true
            // A copy started from the terminal after the last look.
            lock = try window.archive("https://example.org").lock()
            model.remove()
            close(lock)
            try expectText(model.message, "già in corso")
            try expect(model.removing == "other" && FileManager.default.fileExists(atPath: folders[1]), "refused, still asking")
            model.refresh()
            model.remove()
            try expect(!FileManager.default.fileExists(atPath: folders[1]), "deleted when asked")
            try expect(FileManager.default.fileExists(atPath: folders[0]), "only that one")
            try expectNil(window.agent.installedCadence, "no site left, no job")
        }
    }

    func test_scheduleIsWrittenOnTheSettingsOfNow() throws {
        try withWindow([Self.site, .init(name: "other", url: "https://example.org", enabled: false)]) { window in
            let model = window.model!
            model.refresh(askingLaunchd: true)
            try expect(model.isAutomaticOff, "asked for in the settings, not active: said")
            model.setSchedule(.manual, for: "demo")
            try expectNil(window.agent.installedCadence, "switching a site off never switches the job on")
            try expect(!model.isAutomaticOff, "nobody asks any more")

            // Changed by somebody else after the window was opened.
            try window.change { $0.source.paths.append("~/added-meanwhile"); $0.websites[0].rate = 0.5 }
            model.setSchedule(.daily, for: "other")
            let settings = try window.settings
            try expect(settings.source.paths.contains("~/added-meanwhile"), "nothing is lost")
            try expectEqual(settings.websites, [.init(name: "demo", url: Self.url, rate: 0.5, schedule: "manual"),
                                                .init(name: "other", url: "https://example.org", schedule: "daily")], "only that site, and on")
            try expectEqual(window.agent.installedCadence, .daily, "job")
            model.setSchedule(.weekly, for: "other")
            try expectEqual(window.agent.installedCadence, .weekly, "changed")
            window.isJobLoaded = false
            model.refresh(askingLaunchd: true)
            try expect(model.isAutomaticOff, "macOS did not load it: said")
            window.isJobLoaded = true
            model.setSchedule(.manual, for: "other")
            try expectNil(window.agent.installedCadence, "nobody asks: removed")
            model.setSchedule(.daily, for: "gone")
            try expectText(model.message, "non è più fra i siti")
        }
    }

    func test_frequencyWaitsForTheScheduledCopy() throws {
        try withWindow { window in
            let model = window.model!
            model.turnAutomaticOn()
            window.isJobRunning = true
            window.launchctl = []
            for schedule in [WebsiteSchedule.daily, .manual] {
                model.setSchedule(schedule, for: "demo")
                try expectText(model.message, "appena finisce")
                try expectEqual(try window.settings.websites[0].schedule, schedule.rawValue, "the choice is kept")
                try expectEqual(window.agent.installedCadence, .weekly, "the running job is left alone")
            }
            model.poll(isMacIdle: false)
            try expect(!window.launchctl.contains { $0[0] != "list" }, "never stopped: \(window.launchctl)")
            window.isJobRunning = false
            model.poll(isMacIdle: false)
            try expectNil(window.agent.installedCadence, "applied when it ended")
            try expectNil(model.message, "and no longer said")
        }
    }

    // MARK: - Copies

    func test_copiesRunInTheirOwnProcess() throws {
        try withWindow([Self.site, .init(name: "other", url: "https://example.org")]) { window in
            let model = window.model!
            model.copy(try window.row())
            try expectEqual(window.launches, [["website", "backup", "demo"]], "command")
            try expect(try window.row().isRunning && model.isCopying, "shown at once")
            model.copy(try window.row())
            try expectEqual(window.launches.count, 1, "not twice")
            model.copy(try window.row("other"))
            try expectEqual(window.launches.last, ["website", "backup", "other"], "another site does not wait")
            window.endings[1](1, "Copia non riuscita: motivo")
            try expectEqual(try window.row("other").lastError, "Copia non riuscita: motivo", "its own error")
            try expect(try window.row().lastError == nil, "not the other's")

            try window.crawl(Self.url)
            model.suspend(try window.row())
            try expectEqual(window.stopped, [1001], "asked to stop")
            window.endings[0](-15, "")
            try expectEqual(try window.row().activity, .paused(done: 2, queued: 1, reason: nil, byUser: true), "suspended")
            try expect(try window.row().lastError == nil && !model.isCopying, "not a failure")
            model.copy(try window.row())
            try expectEqual(window.launches.last, ["website", "backup", "demo", "--resume"], "goes on as it was")
            window.endings[2](0, "")

            // Started by launchd, or before the app restarted.
            let lock = try window.archive(Self.url).lock()
            model.suspend(try window.row())
            try expectEqual(window.stopped.last, getpid(), "found from the lock")
            close(lock)

            try window.crawl(Self.url) { $0.refusedDrop = .init(previous: 9, found: 4) }
            _ = try window.row()
            model.acceptDrop("demo")
            try expectEqual(window.launches.last, ["website", "accept-drop", "demo"], "accepted")
            window.endings[3](0, "")
            window.isReplacingApp = true
            model.copy(try window.row())
            try expectText(model.message, "si sta aggiornando")
            try expectEqual(window.launches.count, 4, "nothing starts while the app is replaced")
        }
    }

    func test_missedCopyIsCaughtUp() throws {
        try withWindow([Self.site, .init(name: "other", url: "https://example.org")]) { window in
            let model = window.model!
            try window.save(Self.url, daysAgo: 8)
            try window.save("https://example.org", daysAgo: 9)
            model.poll(isMacIdle: true)
            try expect(window.launches.isEmpty, "no schedule, no catch-up")
            model.turnAutomaticOn()
            model.poll(isMacIdle: false)
            window.power = .battery
            model.poll(isMacIdle: true)
            window.power = .unknown
            model.poll(isMacIdle: true)
            try expect(window.launches.isEmpty, "busy or not on wall power")

            window.power = .ac
            model.poll(isMacIdle: true)
            try expectEqual(window.launches, [["website", "backup", "other", "--scheduled"]], "the oldest, as launchd would")
            model.poll(isMacIdle: true)
            window.endings[0](0, "")
            window.now.addTimeInterval(1799)
            model.poll(isMacIdle: true)
            try expectEqual(window.launches.count, 1, "not again within half an hour")
            window.now.addTimeInterval(1)
            model.poll(isMacIdle: true)
            try expectEqual(window.launches.last, ["website", "backup", "demo", "--scheduled"], "then the next one")
            window.endings[1](1, "x")
            window.now.addTimeInterval(1800)
            model.poll(isMacIdle: true)
            try expectEqual(window.launches.count, 2, "one that failed is not insisted on")
            window.now.addTimeInterval(6 * 3600)
            model.poll(isMacIdle: true)
            try expectEqual(window.launches.count, 3, "tried again later")
        }
    }

    func test_catchUpRules() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func site(_ hours: Double?, _ schedule: WebsiteSchedule = .weekly, _ change: (inout WebsiteOverview) -> Void = { _ in }) -> WebsiteOverview {
            var site = WebsiteOverview(name: "demo", address: Self.url)
            site.schedule = schedule
            let date = now.addingTimeInterval(-(hours ?? 0) * 3600)
            if hours != nil { site.copy = .init(isComplete: true, date: date, updated: date, pages: 1, files: 1, bytes: 1, warnings: [], failures: []) }
            change(&site)
            return site
        }
        let paused = WebsiteOverview.Activity.paused(done: 1, queued: 1, reason: nil, byUser: false)
        for (name, site, expected) in [
            ("weekly, just late", site(7 * 24 + 1), false), ("weekly, late", site(7 * 24 + 3), true),
            ("daily, late", site(27, .daily), true), ("monthly, not yet", site(30 * 24, .monthly), false), ("by hand", site(9999, .manual), false),
            ("the first copy waits for the user", site(nil), false), ("interrupted", site(200) { $0.activity = paused }, true),
            ("suspended by the user", site(200) { $0.activity = .paused(done: 1, queued: 1, reason: nil, byUser: true) }, false),
            ("fewer pages: a question", site(200) { $0.activity = .dropRefused(previous: 9, found: 4) }, false),
            ("the site asked to wait", site(200) { $0.retryAt = now.addingTimeInterval(60) }, false), ("running", site(200) { $0.isRunning = true }, false),
        ] { try expectEqual(WebsiteCatchUp.isOverdue(site, now: now), expected, name) }
    }

    func test_jobIsRegisteredAgainAfterAnUpdate() throws {
        try withWindow { window in
            let sites = try window.settings.websiteSites().sites
            try expectEqual(try window.agent.refreshRegistration(for: sites), .notNeeded, "never switched on: left off")
            try expectEqual(window.launchctl, [], "launchd not even asked")
            try window.agent.install(.daily)
            window.launchctl = []
            window.isJobRunning = true
            try expectEqual(try window.agent.refreshRegistration(for: sites), .deferred, "a copy in progress is not stopped")
            try expectEqual(window.launchctl.map { $0[0] }, ["list"], "only asked")
            window.isJobRunning = false
            window.launchctl = []
            try expectEqual(try window.agent.refreshRegistration(for: sites), .refreshed, "registered again")
            try expectEqual(window.launchctl.map { $0[0] }, ["list", "bootout", "bootstrap"], "even if launchd still lists it")
            try expectEqual(window.agent.installedCadence, .weekly, "with what the settings say now")
            try expectEqual(try window.agent.refreshRegistration(for: []), .refreshed, "no site left")
            try expectNil(window.agent.installedCadence, "no job left")
        }
    }

    /// A real process, not this program: exit code, what it said, a signal.
    func test_processReportsItsEnd() throws {
        let logs = FileManager.default.temporaryDirectory.appendingPathComponent("mb4d-process-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: logs) }
        func run(_ script: String, _ body: (Int32) -> Void = { _ in }) throws -> (Int32, String) {
            let result = ResultBox<(Int32, String)>(), done = DispatchSemaphore(value: 0)
            let pid = try WebsiteProcess.run(URL(fileURLWithPath: "/bin/sh"), ["-c", script], logs: logs) { result.value = ($0, $1); done.signal() }
            body(pid)
            guard done.wait(timeout: .now() + 20) == .success, let value = result.value else { throw TestFailure.failed("never ended: \(script)") }
            return value
        }
        let before = BackupEndTests.openDescriptors().all
        try expect(try run("echo fine; echo old >&2") == (0, "old"), "success")
        let failed = try run("printf '\\033[31mError\\033[0m: motivo\\n' >&2; exit 3")
        try expect(failed == (3, "motivo"), "only its own words, readable: \(failed)")
        var isAlone = false
        let killed = try run("exec sleep 30") { pid in
            WebsiteProcess.stop(pid)
            usleep(200_000)
            isAlone = kill(pid, SIGKILL) == 0
        }
        try expect(isAlone && killed.0 == -SIGKILL, "`stop` leaves other programs alone: \(killed)")
        try expectEqual(try String(contentsOf: logs.appendingPathComponent("website.log"), encoding: .utf8), "fine\n", "output is kept in the log")
        do {
            _ = try WebsiteProcess.run(logs.appendingPathComponent("absent"), [], logs: logs, said: { _ in }) { _, _ in }
            throw TestFailure.failed("started a program that is not there")
        } catch is CocoaError {}
        // The app starts one at every copy and stays open for weeks.
        try expectEqual(BackupEndTests.descriptors { $0.all <= before }.all, before, "the logs are closed on our side")
    }
}
