import Darwin
import Foundation

/// The real `website` commands on a temporary home, against the mock server.
final class WebsiteCLITests {
    private final class Desk {
        let bench: WebsiteCrawlerTests.Bench
        let box: SafetyTests.Sandbox
        let config: URL
        var power = PowerSource.ac
        var isStopped: () -> Bool = { false }
        var gate = WebsiteSwapGate(backupIsRunning: { false }, wait: { _ in })
        var launchctl: ScheduleManager.LaunchctlRunner = { _ in (0, "", "") }
        var notes: [String] = []
        /// Reasons not to sleep, now.
        var awake: [String] = []

        init(_ bench: WebsiteCrawlerTests.Bench, sites: [WebsiteConfig]) throws {
            self.bench = bench
            box = try SafetyTests().makeSandbox()
            config = box.root.appendingPathComponent("config.toml")
            try SafetyTests().write("text", to: box.home + "/data/file.txt")
            var settings = SafetyTests().config(box, sources: ["data"])
            settings.websites = sites
            try settings.save(to: config)
        }

        /// What the command printed, and why it failed if it did.
        func attempt(_ arguments: [String]) -> (text: String, error: Error?) {
            var lines: [String] = []
            var command = WebsiteCommand(config: config, home: box.home, destination: { [box] in URL(fileURLWithPath: box.dest) })
            command.environment = .init(boundary: bench.boundary, gate: gate, isCancelled: { [unowned self] in isStopped() }, version: "9.9")
            command.power = { [unowned self] in power }
            command.agent.launchctl = { [unowned self] in launchctl($0) }
            command.keepAwake = { [unowned self] reason in awake.append(reason); return { [unowned self] in awake.removeAll { $0 == reason } } }
            command.say = { lines.append($0) }
            command.notify = { [unowned self] in notes.append("\($0): \($1)") }
            do { try command.run(arguments) } catch { return ((lines + [error.localizedDescription]).joined(separator: "\n"), error) }
            return (lines.joined(separator: "\n"), nil)
        }

        @discardableResult
        func run(_ arguments: String...) throws -> String {
            let (text, error) = attempt(arguments)
            if let error { throw error }
            return text
        }

        @discardableResult
        func refusal(_ arguments: String...) throws -> String {
            let (text, error) = attempt(arguments)
            try expect(error != nil, "accepted: \(arguments)")
            return text
        }

        var settings: Config { get throws { try Config.load(from: config) } }
        var archive: WebsiteArchive {
            get throws { try WebsiteArchive(siteID: WebsiteURL("https://example.com/")!.id, root: WebsiteArchive.root(home: box.home)) }
        }
        var source: String { get throws { "~/Library/Application Support/MacBackup4Dev/Websites/\(try archive.siteID)/current" } }
        func change(_ body: (inout Config) -> Void) throws {
            var fresh = try settings
            body(&fresh)
            try fresh.save(to: config)
        }
    }

    private static let site = WebsiteConfig(name: "demo", url: "https://example.com")

    private func withDesk(sites: [WebsiteConfig] = [WebsiteCLITests.site], _ body: (Desk) throws -> Void) throws {
        try WebsiteCrawlerTests().withBench { bench in
            let desk = try Desk(bench, sites: sites)
            defer { SafetyTests().cleanup(desk.box) }
            try body(desk)
        }
    }

    private func expectText(_ text: String, _ parts: String...) throws {
        for part in parts { try expect(text.contains(part), "«\(part)» is missing from:\n\(text)") }
    }

    // MARK: - Settings

    func test_addListRemove() throws {
        try withDesk(sites: []) { desk in
            try expectText(try desk.run("backup"), "Nessun sito configurato")
            try expectText(try desk.run("backup", "--scheduled"), "Nessun sito configurato")
            try expectText(try desk.run("status"), "Nessun sito configurato")

            try expectText(try desk.run("add", "https://www.example.com/"), "example-com", "non è stato contattato")
            try desk.run("add", "https://example.org", "--name", "other")
            try expectEqual(try desk.settings.websites, [.init(name: "example-com", url: "https://www.example.com/"),
                                                         .init(name: "other", url: "https://example.org")], "written")
            try expectEqual(try desk.settings.source.paths, [desk.box.home + "/data"], "the other settings are untouched")
            try expectText(try desk.refusal("add", "https://example.net", "--name", "other"), "già un sito")
            try expectText(try desk.refusal("add", "http://example.com", "--name", "third"), "https://")
            try expectText(try desk.refusal("add", "https://example.com/", "--name", "third"), "stesso sito")
            try expectText(try desk.refusal("add", "https://example.net", "--name", "a b"), "Nome del sito non valido")
            try expectText(try desk.run("list"), "example-com", "other", "ogni settimana", "nessuna copia")

            try desk.run("remove", "example-com")
            try expectEqual(try desk.settings.websites.map(\.name), ["other"], "removed")
            try expectText(try desk.refusal("remove", "example-com"), "Nessun sito si chiama")
            try expect(desk.bench.times.isEmpty, "no site was contacted")
            try expect(!FileManager.default.fileExists(atPath: WebsiteArchive.root(home: desk.box.home).path), "no folder was made")
        }
    }

    func test_deletingAnArchiveIsExplicit() throws {
        try withDesk { desk in
            desk.bench.smallSite(2)
            try desk.run("backup", "demo")
            let folder = try desk.archive.folder.path
            try expectText(try desk.run("remove", "demo", "--delete-archive"), "Anteprima", folder)
            try expectEqual(try desk.settings.websites.count, 1, "a preview changes nothing")

            desk.gate.backupIsRunning = { true }
            try expectText(try desk.refusal("remove", "demo", "--delete-archive", "--yes"), "backup del Mac è in corso")
            desk.gate.backupIsRunning = { false }
            let lock = try desk.archive.lock()
            try expect(try desk.archive.isInUse, "a crawl is seen")
            try expectEqual(try desk.archive.owner, getpid(), "and who runs it")
            try expectText(try desk.refusal("remove", "demo", "--delete-archive", "--yes"), "già in corso")
            close(lock)
            try expect(try !desk.archive.isInUse, "and its end too")
            try expect(try desk.archive.owner == nil, "an old number is never used")
            try expect(FileManager.default.fileExists(atPath: folder + "/current/manifest.json"), "still there")

            try desk.run("remove", "demo")
            try expect(FileManager.default.fileExists(atPath: folder), "the copy stays by default")
            try expect(try desk.settings.source.paths.contains(desk.source), "and is still backed up")
            try desk.run("add", "https://example.com", "--name", "demo")
            try desk.run("remove", "demo", "--delete-archive", "--yes")
            try expect(!FileManager.default.fileExists(atPath: folder), "deleted when asked twice")
            try expectEqual(try desk.settings.source.paths, [desk.box.home + "/data"], "no source left without its folder")
        }
    }

    func test_wrongArgumentsAskNothing() throws {
        try withDesk { desk in
            for arguments in [["demo", "--max-page", "3"], ["demo", "--max-pages"], ["demo", "--max-pages", "0"], ["demo", "--max-pages", "--restart"],
                              ["demo", "--rate", "3"], ["demo", "--rate", "fast"], ["demo", "--only", "blog"], ["demo", "--resume", "--restart"],
                              ["demo", "other"], ["other"]] {
                try expect(desk.attempt(["backup"] + arguments).error != nil, "accepted: \(arguments)")
            }
            for arguments in [["demo"], ["demo", "--to"], ["demo", "--page", "/a", "--all", "--to", "x"], ["demo", "--pages", "/a", "--to", "x"]] {
                try expectText(desk.attempt(["export"] + arguments).text, "Uso: website export")
            }
            for reading in [["export", "--to", "x"], ["preview"]] { try expectText(desk.attempt(reading).text, "non c'è una copia") }
            try expect(desk.bench.times.isEmpty, "nothing was asked")
        }
    }

    // MARK: - Copying

    func test_onlyTheFirstCompleteCopyEntersTheMacBackup() throws {
        try withDesk { desk in
            desk.bench.smallSite(4)
            desk.bench.server.on("example.com/4", .status(404))
            let first = try desk.run("backup", "demo", "--max-pages", "2")
            try expectText(first, "PARZIALE", "2 salvate")
            try expect(try !desk.settings.source.paths.contains(desk.source), "a partial copy is not a source")
            try expectText(try desk.run("status", "demo"), "PARZIALE", "Impostazioni del pannello: non importate")

            // The settings change during the crawl: the source must be added to what is there at the end.
            desk.bench.server.on("example.com/3") { _ in
                try? desk.change { $0.source.paths.append("~/added-meanwhile") }
                return .html("<title>3</title>")
            }
            let whole = try desk.run("backup", "demo")
            try expectText(whole, "copia completa", "messa al suo posto", "4 salvate, 1 non trovate (404), 0 fuori dal sito",
                           "robots.txt: rispettato", "fra le cartelle salvate")
            try expectEqual(try desk.settings.source.paths, [desk.box.home + "/data", "~/added-meanwhile", desk.source], "added, nothing lost")
            try expectText(try desk.run("status"), "ultima copia completa", "4 salvate", "nessuno da confermare", "è fra le cartelle salvate")

            // A source the user took out stays out, and it is said.
            try desk.change { $0.source.paths.removeAll { $0.hasPrefix("~/Library") } }
            let update = try desk.run("backup", "demo", "--only", "/1")
            try expectText(update, "aggiornata solo in parte", "NON è fra le cartelle salvate")
            try expect(try !desk.settings.source.paths.contains(desk.source), "not added again")
            try expectText(try desk.run("status"), "aggiornata in parte il")
        }
    }

    func test_scheduledRuns() throws {
        try withDesk { desk in
            desk.bench.smallSite(1)
            for source in [PowerSource.battery, .unknown] {
                desk.power = source
                try expectEqual(try desk.run("backup", "--scheduled"), PowerGate.skipMessage, "\(source)")
            }
            desk.power = .ac
            try desk.change { $0.websites[0].enabled = false }
            for arguments in [["backup", "--scheduled"], ["backup", "demo", "--scheduled"], ["backup"]] {
                try expectText(desk.attempt(arguments).text, "Nessun sito da copiare")
            }
            try desk.change { $0.websites[0].enabled = true; $0.websites[0].schedule = "manual" }
            try expectText(try desk.run("backup", "--scheduled"), "Nessun sito da copiare")
            try expect(desk.bench.times.isEmpty, "nothing was asked")

            // The job starts every day for another site: this one is read once a week.
            try desk.change {
                $0.websites[0].schedule = "weekly"
                $0.websites.append(.init(name: "daily", url: "https://example.org", schedule: "daily"))
            }
            desk.bench.server.on("example.org/", .html("<title>Other</title>"))
            var read: [Int] = []
            for day in 0..<8 {
                desk.bench.server.forget()
                try desk.run("backup", "--scheduled")
                try expectEqual(desk.bench.count("example.org/"), 1, "the daily site, day \(day)")
                if desk.bench.count("example.com/") > 0 { read.append(day) }
                desk.bench.clock.advance(86_400 - 600)
            }
            try expectEqual(read, [0, 7], "once a week")

            // Someone else is copying: not a failure for the job, one for a person.
            let lock = try desk.archive.lock()
            defer { close(lock) }
            try desk.change { $0.websites.removeLast() }
            try expectText(try desk.run("backup", "--scheduled"), "già in corso")
            try expectEqual(desk.notes, [], "no notification")
            try expectText(try desk.refusal("backup", "demo"), "già in corso")
        }
    }

    func test_theMacStaysAwakeDuringACopy() throws {
        try withDesk { desk in
            desk.bench.smallSite(1)
            var during: [String] = []
            desk.bench.server.on("example.com/1") { _ in during = desk.awake; return .html("<title>1</title>") }
            try desk.run("backup", "demo")
            try expectEqual(during, ["Copia del sito demo"], "awake while copying")
            try expectEqual(desk.awake, [], "free to sleep afterwards")

            let lock = try desk.archive.lock()
            defer { close(lock) }
            try desk.refusal("backup", "demo")
            try expectEqual(desk.awake, [], "also after a failure")
        }
    }

    func test_stopSignalAndResume() throws {
        let stop = CLIHandler.stopOnSignals()
        defer {
            stop.sources.forEach { $0.cancel() }
            for number in [SIGINT, SIGTERM] { signal(number, SIG_DFL) }
        }
        try withDesk { desk in
            desk.bench.smallSite(4)
            desk.isStopped = { stop.flag.cancelled }
            desk.bench.server.on("example.com/2") { _ in
                kill(getpid(), SIGTERM)
                let limit = Date().addingTimeInterval(10)
                while !stop.flag.cancelled, Date() < limit { usleep(1000) }
                return .html("<title>2</title>")
            }
            try expectText(try desk.run("backup", "demo"), "Copia interrotta", "--resume")
            try expect(try desk.archive.currentManifest() == nil, "nothing half-made is published")
            try expect(try !desk.settings.source.paths.contains(desk.source), "nor backed up")
            try expectText(try desk.run("status"), "lasciata a metà", "in coda")
            try expect(try desk.archive.savedProgress()?.crawl.pause?.contains("Copia interrotta") == true, "the reason is kept for the app")
            try desk.archive.setPausedByUser(true)

            desk.isStopped = { false }
            desk.bench.server.forget()
            try expectText(try desk.run("backup", "--resume"), "copia completa", "5 salvate")
            try expectEqual(desk.bench.count("example.com/1"), 0, "what was done is not asked again")
            try expect(try !desk.archive.isPausedByUser, "going on forgets the pause")
            try expect(try desk.settings.source.paths.contains(desk.source), "complete, so backed up")
            desk.bench.server.forget()
            try expectText(try desk.run("backup", "--resume"), "Nessuna copia lasciata a metà")
            try expect(desk.bench.server.requests.isEmpty, "nothing to go on with")
        }
    }

    func test_stopWhileTheMacBackupRuns() throws {
        try withDesk { desk in
            desk.bench.smallSite(1)
            var waits = 0
            desk.gate = WebsiteSwapGate(backupIsRunning: { true }, wait: { _ in waits += 1 }, isCancelled: { waits == 2 })
            try expectText(try desk.run("backup", "demo"), "Copia pronta")
            try expectEqual(waits, 2, "a stop does not wait six hours")
            try expect(try !desk.settings.source.paths.contains(desk.source), "not in place yet")
            try expectText(try desk.run("status"), "pronta, aspetta la fine del backup")

            desk.gate = WebsiteSwapGate(backupIsRunning: { false }, wait: { _ in })
            desk.bench.server.forget()
            try expectText(try desk.run("backup", "demo"), "copia completa")
            try expect(desk.bench.server.requests.isEmpty, "only put in place")
            try expect(try desk.settings.source.paths.contains(desk.source), "the first complete copy, even if late")
        }
    }

    func test_dropIsShownAndAccepted() throws {
        try withDesk { desk in
            desk.bench.smallSite(4)
            try desk.run("backup", "demo")
            try expectText(try desk.refusal("accept-drop", "demo"), "non ha un calo")
            desk.bench.server.on("example.com/4", .status(404))
            try expectText(try desk.run("backup", "--scheduled"), "4 pagine invece di 5", "accept-drop demo")
            try expectEqual(desk.notes.count, 1, "the user is told: \(desk.notes)")
            try expectText(try desk.run("status"), "trovate 4 invece di 5")

            desk.bench.server.forget()
            try expectText(try desk.run("accept-drop", "demo"), "Accetto 4 pagine invece di 5", "copia completa", "1 non più sul sito")
            try expectEqual(desk.bench.server.asked, ["example.com/robots.txt"], "no page is read again")
            try expectText(try desk.run("status"), "nessuno da confermare")
            try expectText(try desk.refusal("accept-drop", "demo"), "non ha un calo")
        }
    }

    // MARK: - Snapshots

    func test_verifyAndDiffSnapshots() throws {
        try withDesk { desk in
            desk.bench.smallSite(3)
            try expectText(try desk.refusal("verify", "demo"), "Verifica non superata")
            try desk.run("backup", "demo")
            try expectText(try desk.run("verify"), "tutti come nell'elenco")
            func snapshot() throws -> URL {
                let result = try SafetyTests().runEngine(desk.settings, desk.box)
                try expect(result.manifest.complete, "complete: \(result.manifest.incompleteReasons)")
                return result.snapshot
            }
            let first = try snapshot()
            desk.bench.server.on("example.com/1", .html("<title>Page 1</title>changed<img src=/1.png>"))
            desk.bench.server.on("example.com/2.png", .file("another image", "image/png"))
            desk.bench.server.on("example.com/3", .status(404))
            desk.bench.server.on("example.com/", .html("<a href=/1>1</a><a href=/2>2</a><a href=/4>4</a>"))
            desk.bench.server.on("example.com/4", .html("<title>Page 4</title>"))
            try desk.run("backup", "demo")
            let second = try snapshot()

            let changes = try desk.run("diff", "demo", "--from", first.lastPathComponent, "--to", second.lastPathComponent)
            try expectText(changes, "+ https://example.com/4", "- https://example.com/3", "~ https://example.com/1", "~ https://example.com/2",
                           "Pagine: 1 aggiunte, 1 tolte, 3 cambiate")
            try expectText(try desk.run("diff", "demo", "--from", second.lastPathComponent, "--to", second.lastPathComponent),
                           "0 aggiunte, 0 tolte, 0 cambiate")
            for name in [first, second].map(\.lastPathComponent) {
                try expectText(try desk.run("verify", "demo", "--snapshot", name), "tutti come nell'elenco")
            }

            // The backup read the pages before the exchange and the list after it.
            let relative = try String(desk.source.dropFirst(2))
            let page = WebsiteLayout.page(WebsiteURL("https://example.com/1")!.id, WebsiteLayout.rawHTML)
            let mixed = second.appendingPathComponent(relative).appendingPathComponent(page)
            try FileManager.default.removeItem(at: mixed)
            try AppBundleCopy.copyRegularFile(from: first.appendingPathComponent(relative).appendingPathComponent(page).path, to: mixed.path)
            try expectText(try desk.refusal("verify", "demo", "--snapshot", second.lastPathComponent),
                           "file diversi dall'elenco: 1", page, "copia mista", "Verifica non superata")
            for name in ["../dest", "2020-01-01_000000"] { try expectText(try desk.refusal("verify", "demo", "--snapshot", name), "Snapshot non trovato") }
        }
    }

    // MARK: - Schedule

    func test_scheduleHasItsOwnJob() throws {
        try withDesk { desk in
            var calls: [[String]] = []
            var isRunning = false
            desk.launchctl = { calls.append($0); return (0, isRunning && $0[0] == "list" ? "\"PID\" = 7;" : "", "") }
            let folder = desk.box.home + "/Library/LaunchAgents/"
            let path = folder + "com.roberdan.macbackup4dev.websites.plist"
            // The job of the Mac backup, as it is.
            let backupJob = folder + "com.roberdan.macbackup4dev.plist"
            try SafetyTests().write("backup", to: backupJob)
            try expectText(try desk.run("schedule"), "non attiva")

            try expectText(try desk.run("schedule", "on"), "ogni domenica alle 3:00")
            let plist = NSDictionary(contentsOfFile: path) as? [String: Any] ?? [:]
            try expectEqual(plist["Label"] as? String, "com.roberdan.macbackup4dev.websites", "own label")
            try expectEqual((plist["ProgramArguments"] as? [String])?.dropFirst().joined(separator: " "), "website backup --scheduled", "command")
            try expectEqual(plist["StartCalendarInterval"] as? [String: Int], ["Weekday": 0, "Hour": 3, "Minute": 0], "weekly")
            try expectEqual(plist["RunAtLoad"] as? Bool, false, "logging in does not start a crawl")
            try expectEqual(calls.map { $0[0] }, ["bootstrap"], "loaded")
            try expectText(try desk.run("schedule", "show"), "ogni domenica alle 3:00")

            for (schedule, start) in [("daily", ["Hour": 3, "Minute": 0]), ("monthly", ["Day": 1, "Hour": 3, "Minute": 0])] {
                try desk.change { $0.websites[0].schedule = schedule }
                try expectText(try desk.run("schedule", "show"), "esegui di nuovo website schedule on")
                try desk.run("schedule", "on")
                try expectEqual(NSDictionary(contentsOfFile: path)?["StartCalendarInterval"] as? [String: Int], start, schedule)
            }
            isRunning = true
            calls = []
            try expectText(try desk.refusal("schedule", "on"), "in corso")
            try expectEqual(calls, [["list", "com.roberdan.macbackup4dev.websites"]], "a crawl in progress is not stopped to change its job")

            try desk.run("schedule", "off")
            try expectEqual(calls.last, ["bootout", "gui/\(getuid())", path], "only its own job")
            try expect(!FileManager.default.fileExists(atPath: path), "removed")
            try desk.run("schedule", "off")
            try desk.change { $0.websites[0].schedule = "manual" }
            try expectText(try desk.refusal("schedule", "on"), "Nessun sito attivo")
            try expectEqual(try String(contentsOfFile: backupJob, encoding: .utf8), "backup", "the Mac backup job is untouched")
            try expect(desk.bench.times.isEmpty, "no site was contacted")
        }
    }
}
