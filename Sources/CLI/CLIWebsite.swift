import Foundation

extension CLIHandler {
    static func runWebsite(subArgs: [String], configPath: String?, home: String) throws {
        let config = configPath.map { URL(fileURLWithPath: expandPath($0)) } ?? Config.defaultPath
        var command = WebsiteCommand(config: config, home: home, destination: { try destination(configPath).1 })
        // Stop between two requests, with the progress saved, instead of dying in the middle. The other
        // commands keep the ordinary Ctrl-C.
        let stop = ["backup", "accept-drop", "export", "preview"].contains(subArgs.first) ? stopOnSignals() : (flag: StopFlag(), sources: [])
        defer { stop.sources.forEach { $0.cancel() } }
        command.environment.isCancelled = { stop.flag.cancelled }
        command.environment.gate = WebsiteSwapGate(
            backupIsRunning: {
                WebsiteSwapGate.macBackupIsRunning(destination: (try? Config.load(from: config))?.destination.path)
            },
            wait: { seconds in
                let end = Date().addingTimeInterval(seconds)
                while Date() < end, !stop.flag.cancelled { Thread.sleep(forTimeInterval: 1) }
            },
            isCancelled: { stop.flag.cancelled })
        command.environment.camera = { try WebsiteRenderer(folder: $0) }
        try command.run(subArgs)
    }
}

/// The `website` commands. Everything outside (network, power, launchd, notifications) is a property,
/// so a test runs the real commands on a sandbox.
struct WebsiteCommand {
    let config: URL
    let home: String
    /// The folder of the Mac snapshots, opened when needed.
    let destination: () throws -> URL
    var environment = WebsiteCrawler.Environment()
    var power: () -> PowerSource = PowerGate.currentSource
    var agent: WebsiteAgent
    var say: (String) -> Void = { print($0) }
    /// Keeps the Mac from falling asleep until the returned closure is called.
    var keepAwake: (_ reason: String) -> () -> Void = WebsiteProcess.keepAwake
    var notify: (_ title: String, _ body: String) -> Void = { CLIHandler.notify(title: $0, body: $1) }

    init(config: URL, home: String, destination: @escaping () throws -> URL) {
        self.config = config
        self.home = home
        self.destination = destination
        agent = WebsiteAgent(home: home)
    }

    func run(_ arguments: [String]) throws {
        let rest = Array(arguments.dropFirst())
        switch arguments.first {
        case "add": try add(rest)
        case "list": try list(rest)
        case "remove": try remove(rest)
        case "backup": try backup(rest)
        case "status": try status(rest)
        case "verify": try verify(rest)
        case "accept-drop": try acceptDrop(rest)
        case "diff": try diff(rest)
        case "schedule": try schedule(rest)
        case "import-panel": try importPanel(rest)
        case "export": try export(rest)
        case "preview": try preview(rest)
        default:
            throw CLIHandler.err("Uso: website add|list|remove|backup|status|verify|accept-drop|diff|schedule|import-panel|export|preview (vedi: help)")
        }
    }

    // MARK: - Arguments

    /// Refuses what it does not know: a mistyped `--max-pages` must not start a crawl of the whole site.
    private struct Arguments {
        var names: [String] = []
        var values: [String: String] = [:]
        var switches: Set<String> = []

        init(_ arguments: [String], names count: ClosedRange<Int>, valued: Set<String> = [], switches allowed: Set<String> = [],
             usage: String) throws {
            let refusal = CLIHandler.err("Uso: website \(usage)")
            var rest = arguments[...]
            while let argument = rest.popFirst() {
                if valued.contains(argument) {
                    guard values[argument] == nil, let value = rest.popFirst(), !value.hasPrefix("--") else { throw refusal }
                    values[argument] = value
                } else if allowed.contains(argument) {
                    switches.insert(argument)
                } else {
                    guard !argument.hasPrefix("-") else { throw refusal }
                    names.append(argument)
                }
            }
            guard count.contains(names.count) else { throw refusal }
        }
    }

    // MARK: - Settings

    private func freshConfig() throws -> Config { try Config.load(from: config) }

    /// Reads the settings again and saves only this change. The app may be writing them too.
    func changeConfig(_ change: (inout Config) throws -> Void) throws {
        let before = try Data(contentsOf: config)
        var fresh = try freshConfig()
        try change(&fresh)
        guard try Data(contentsOf: config) == before else {
            throw CLIHandler.err("Le impostazioni sono cambiate in questo momento: riprova")
        }
        try fresh.save(to: config)
    }

    private func website(_ name: String, in config: Config) throws -> WebsiteConfig {
        guard let found = config.websites.first(where: { $0.name == name }) else {
            throw CLIHandler.err("Nessun sito si chiama «\(name)» (vedi: website list)")
        }
        return found
    }

    private func site(_ name: String, in config: Config) throws -> WebsiteSite {
        let site = try website(name, in: config).site()
        if let usable = config.websiteSites().sites.first(where: { $0.siteID == site.siteID }), usable.name != name {
            throw WebsiteSiteError.duplicate(name, usable.name)
        }
        return site
    }

    /// The site named, or all of them. Says which sections cannot be used.
    private func sites(_ names: [String], in config: Config) throws -> [WebsiteSite] {
        if let name = names.first { return [try site(name, in: config)] }
        let (sites, problems) = config.websiteSites()
        for problem in problems { say(CLIHandler.yellow("Sito ignorato: \(problem.localizedDescription)")) }
        if config.websites.isEmpty { say("Nessun sito configurato. Per aggiungerne uno: website add <url>") }
        return sites
    }

    private func archive(_ site: WebsiteSite) throws -> WebsiteArchive {
        try WebsiteArchive(siteID: site.siteID, root: WebsiteArchive.root(home: home))
    }

    private func add(_ arguments: [String]) throws {
        let arguments = try Arguments(arguments, names: 1...1, valued: ["--name"], usage: "add <url> [--name NOME]")
        var website = WebsiteConfig(name: arguments.values["--name"] ?? "", url: arguments.names[0])
        if website.name.isEmpty { website.name = try Self.name(for: website.url) }
        let site = try website.site()
        try changeConfig { config in
            guard !config.websites.contains(where: { $0.name == site.name }) else {
                throw CLIHandler.err("C'è già un sito chiamato «\(site.name)»: scegli un altro nome")
            }
            if let other = config.websites.first(where: { (try? $0.site().siteID) == site.siteID }) {
                throw WebsiteSiteError.duplicate(site.name, other.name)
            }
            config.websites.append(website)
        }
        say(CLIHandler.green("Sito aggiunto: \(site.name) — \(site.url.absoluteString)"))
        say("Il sito non è stato contattato. Per una prova: website backup \(site.name) --max-pages 10")
    }

    /// `https://www.example.com/` → `example-com`.
    static func name(for url: String) throws -> String {
        guard let address = WebsiteURL(url) else { throw WebsiteSiteError.invalidURL(url) }
        let host = address.host.hasPrefix("www.") ? String(address.host.dropFirst(4)) : address.host
        return String(host.replacingOccurrences(of: ".", with: "-").prefix(64))
    }

    private func list(_ arguments: [String]) throws {
        _ = try Arguments(arguments, names: 0...0, usage: "list")
        for site in try sites([], in: freshConfig()) {
            let robots = site.robots == .ownerOverride ? " · divieti di robots.txt ignorati (proprietario)" : ""
            say("\(CLIHandler.bold(site.name))  \(site.url.absoluteString)")
            say("  \(site.enabled ? "attivo" : "sospeso") · \(Self.describe(site.schedule)) · \(site.rate) richieste al secondo\(robots)")
            say("  \(Self.lastCopy(try archive(site).currentManifest()))")
        }
    }

    private static func describe(_ schedule: WebsiteSchedule) -> String {
        switch schedule {
        case .manual: return "solo a mano"
        case .daily: return "ogni giorno"
        case .weekly: return "ogni settimana"
        case .monthly: return "ogni mese"
        }
    }

    private func remove(_ arguments: [String]) throws {
        let arguments = try Arguments(arguments, names: 1...1, switches: ["--delete-archive", "--yes"],
                                      usage: "remove NOME [--delete-archive --yes]")
        let name = arguments.names[0]
        let fresh = try freshConfig()
        let website = try website(name, in: fresh)
        // A section that cannot be used can still be removed.
        let archive = try (try? website.site()).map(self.archive)
        guard arguments.switches.contains("--delete-archive") else {
            try changeConfig { $0.websites.removeAll { $0.name == name } }
            say(CLIHandler.green("Sito tolto: \(name)"))
            if let archive, FileManager.default.fileExists(atPath: archive.folder.path) {
                say("La copia resta in \(archive.folder.path), e nel backup del Mac se era già fra le cartelle salvate.")
            }
            return
        }

        guard let archive else { throw CLIHandler.err("L'indirizzo di «\(name)» non è valido: non so quale copia eliminare") }
        if let other = fresh.websites.first(where: { $0.name != name && (try? $0.site().siteID) == archive.siteID }) {
            throw WebsiteSiteError.duplicate(name, other.name)
        }
        guard arguments.switches.contains("--yes") else {
            say("Anteprima: verrebbero eliminati il sito «\(name)» e la sua copia in \(archive.folder.path)")
            say("  \(Self.lastCopy(archive.currentManifest()))")
            if let panel = WebsitePanel.read(in: archive.current) { say("  Comprese le impostazioni del pannello, \(panel.summary)") }
            say("Le copie già negli snapshot del Mac restano. Aggiungi --yes per eliminare davvero.")
            return
        }
        guard !environment.gate.backupIsRunning() else {
            throw CLIHandler.err("Il backup del Mac è in corso e potrebbe leggere questa copia: riprova quando ha finito")
        }
        let exists = FileManager.default.fileExists(atPath: archive.folder.path)
        let lock = exists ? try archive.lock() : -1
        defer { if lock >= 0 { close(lock) } }
        // The settings first: a source that no longer exists is worse than a folder left behind.
        try changeConfig {
            $0.websites.removeAll { $0.name == name }
            $0.source.paths.removeAll { ConfigDiscovery.expand($0, home: home) == archive.current.path }
        }
        if exists { try FileManager.default.removeItem(at: archive.folder) }
        say(CLIHandler.green("Sito e copia eliminati: \(name)"))
    }

    // MARK: - Mac backup

    private func describe(_ protection: WebsiteProtection, _ archive: WebsiteArchive) -> String {
        let source = ConfigDiscovery.contract(archive.current.path, home: home)
        switch protection {
        case .saved: return "la copia è fra le cartelle salvate"
        case .missing: return CLIHandler.yellow("la copia NON è fra le cartelle salvate. Per aggiungerla: config add \"\(source)\"")
        case .declined: return CLIHandler.yellow("la copia non viene salvata, come hai scelto in «Scegli cartelle»")
        case .excluded: return CLIHandler.yellow("la copia NON viene salvata: una tua esclusione la lascia fuori")
        }
    }

    /// After the first complete copy only: later, a missing source is a choice of the user, to be shown
    /// and not undone.
    private func addToMacBackup(_ site: WebsiteSite, _ archive: WebsiteArchive) throws {
        let fresh = try freshConfig()
        // Removed while the crawl was running.
        guard fresh.websites.contains(where: { (try? $0.site().siteID) == site.siteID }),
              WebsiteProtection(archive, in: fresh, home: home) == .missing else { return }
        try changeConfig { $0.source.paths.append(ConfigDiscovery.contract(archive.current.path, home: home)) }
        Log.info("Website \(site.siteID): first complete copy, added to the backup sources")
    }

    // MARK: - Copying

    private func backup(_ arguments: [String]) throws {
        let usage = "backup [NOME] [--resume | --restart] [--rate N] [--only PERCORSO] [--max-pages N] [--no-screenshots] [--scheduled]"
        let arguments = try Arguments(arguments, names: 0...1, valued: ["--rate", "--only", "--max-pages"],
                                      switches: ["--resume", "--restart", "--no-screenshots", "--scheduled"], usage: usage)
        let isScheduled = arguments.switches.contains("--scheduled")
        let isResuming = arguments.switches.contains("--resume")
        var options = WebsiteCrawler.Options(only: arguments.values["--only"], restart: arguments.switches.contains("--restart"))
        guard !isResuming || (!options.restart && options.only == nil) else {
            throw CLIHandler.err("--resume continua la copia lasciata a metà così com'era: non si usa con --restart o --only")
        }
        options.screenshots = !arguments.switches.contains("--no-screenshots")
        if let text = arguments.values["--max-pages"] {
            guard let count = Int(text), count > 0 else { throw CLIHandler.err("Numero di pagine non valido: «\(text)»") }
            options.maxPages = count
        }
        var rate: Double?
        if let text = arguments.values["--rate"] {
            guard let value = Double(text) else { throw CLIHandler.err("Velocità non valida: «\(text)»") }
            rate = value
        }
        guard !isScheduled || PowerGate.scheduledBackupAllowed(reader: power) else {
            say(PowerGate.skipMessage)
            Log.info("Website: \(PowerGate.skipMessage)")
            return
        }

        let fresh = try freshConfig()
        let named = arguments.names.first
        var chosen = try sites(arguments.names, in: fresh).filter { $0.enabled || (named != nil && !isScheduled) }
        if isScheduled {
            let cadence = WebsiteAgent.cadence(of: fresh.websiteSites().sites)
            chosen = try chosen.filter { try isDue($0, cadence: cadence) }
        }
        if isResuming {
            chosen = try chosen.filter { try isInterrupted(archive($0)) }
        }
        if chosen.isEmpty, !fresh.websites.isEmpty {
            say(isResuming ? "Nessuna copia lasciata a metà." : "Nessun sito da copiare adesso.")
        }

        var failed: [String] = []
        for var site in chosen where !environment.isCancelled() {
            do {
                if let rate {
                    var website = try website(site.name, in: fresh)
                    website.rate = rate
                    site = try website.site()
                }
                var options = options
                if isResuming { options.only = try archive(site).savedProgress()?.crawl.only }
                try copy(site, options, isScheduled: isScheduled)
            } catch WebsiteArchiveError.inUse where isScheduled {
                say("\(site.name): \(WebsiteArchiveError.inUse.localizedDescription)")
            } catch {
                Log.error("Website \(site.siteID): \(error.localizedDescription)")
                if isScheduled { notify("Copia del sito non riuscita", "\(site.name): \(error.localizedDescription)") }
                if named != nil { throw error }
                say(CLIHandler.red("\(site.name): \(error.localizedDescription)"))
                failed.append(site.name)
            }
        }
        if !failed.isEmpty { throw CLIHandler.err("Copia non riuscita: \(failed.joined(separator: ", "))") }
    }

    /// The job starts as often as the most frequent site asks: the others wait for their turn.
    private func isDue(_ site: WebsiteSite, cadence: WebsiteSchedule?) throws -> Bool {
        guard site.schedule != .manual else { return false }
        let archive = try archive(site)
        guard site.schedule != cadence, !isInterrupted(archive), let last = archive.currentManifest()?.wholeCrawlAt else { return true }
        return environment.boundary.now().timeIntervalSince(last) >= WebsiteAgent.minimumDays(site.schedule) * 86_400
    }

    private func isInterrupted(_ archive: WebsiteArchive) -> Bool { archive.savedProgress().map { $0.refusedDrop == nil } ?? false }

    private func acceptDrop(_ arguments: [String]) throws {
        let name = try Arguments(arguments, names: 1...1, usage: "accept-drop NOME").names[0]
        let site = try site(name, in: freshConfig())
        guard let progress = try archive(site).savedProgress(), let drop = progress.refusedDrop else {
            throw CLIHandler.err("«\(name)» non ha un calo di pagine da accettare")
        }
        say("Accetto \(drop.found) pagine invece di \(drop.previous). Quelle mancanti restano nella copia come rimosse dal sito.")
        // Exactly what was refused: no other page is asked.
        try copy(site, .init(only: progress.crawl.only, maxPages: max(1, progress.done.count), acceptDrop: true), isScheduled: false)
    }

    private func copy(_ site: WebsiteSite, _ options: WebsiteCrawler.Options, isScheduled: Bool) throws {
        let archive = try archive(site)
        let wasComplete = archive.currentManifest()?.complete == true
        archive.setPausedByUser(false)
        let release = keepAwake("Copia del sito \(site.name)")
        defer { release() }
        say("\(CLIHandler.bold(site.name)): copia di \(site.url.absoluteString), \(site.rate) richieste al secondo al massimo")
        let report = try WebsiteCrawler.run(site, archive: archive, options: options, environment: environment)
        var problem: Error?
        if case .swapped(let manifest) = report.outcome, manifest.complete, !wasComplete {
            // The copy is good even if the settings cannot be written: the summary comes first.
            do { try addToMacBackup(site, archive) } catch { problem = error }
        }
        try summarize(report, site, archive)
        if isScheduled, case .refusedDrop = report.outcome { notify("Sito con molte pagine in meno", "\(site.name): \(report.message)") }
        if let problem { throw problem }
    }

    private func summarize(_ report: WebsiteCrawlReport, _ site: WebsiteSite, _ archive: WebsiteArchive) throws {
        let pages: [WebsitePage]
        let files: Int, bytes: Int64
        if case .swapped(let manifest) = report.outcome {
            pages = Self.pages(archive)
            (files, bytes) = (manifest.assets, manifest.bytes)
            let state = !manifest.complete ? CLIHandler.yellow("copia PARZIALE")
                : manifest.isWholeCrawl ? CLIHandler.green("copia completa") : CLIHandler.green("copia completa, aggiornata solo in parte")
            say("\(state), messa al suo posto")
        } else {
            let progress = archive.savedProgress()
            pages = progress.map { Array($0.pages.values) } ?? []
            (files, bytes) = (progress?.assets.count ?? 0, progress?.assets.values.reduce(0) { $0 + $1.size } ?? 0)
            say(CLIHandler.yellow(Self.headline(report.outcome, report)))
            switch report.outcome {
            case .postponed: say("  Per completarla: website backup \(site.name)")
            case .refusedDrop: say("  Se il sito si è davvero ridotto: website accept-drop \(site.name)")
            case .paused: say("  Per continuare: website backup \(site.name) --resume")
            case .swapped: break
            }
        }
        say("  Pagine: \(Self.count(pages))")
        say("  File: \(files) · \(BackupEngine.formatBytes(UInt64(max(0, bytes)))) in tutto")
        if let shots = report.screenshots {
            say("  Immagini delle pagine: \(shots.taken) nuove, \(shots.kept) invariate, \(shots.failed) non riuscite")
        }
        list("Avvisi", report.warnings)
        list("Non letti", report.failures.map { "\($0.url) (\($0.reason))" })
        say("  robots.txt: " + (report.robots.policy == .respect ? "rispettato"
            : "divieti ignorati per scelta del proprietario, \(report.robots.ignored) richieste"))
        if case .swapped(let manifest) = report.outcome {
            say("  Backup del Mac: " + (manifest.complete ? describe(WebsiteProtection(archive, in: try freshConfig(), home: home), archive)
                : "la copia entrerà fra le cartelle salvate quando sarà completa"))
        }
    }

    /// Without the part about robots.txt, which has its own line.
    private static func headline(_ outcome: WebsiteCrawlReport.Outcome, _ report: WebsiteCrawlReport) -> String {
        WebsiteCrawlReport(outcome: outcome, pages: report.pages, failures: [], warnings: [],
                           robots: .init(policy: report.robots.policy, ignored: 0)).message
    }

    private static func pages(_ archive: WebsiteArchive) -> [WebsitePage] {
        WebsiteJSON.read(WebsiteIndex.self, archive.current.appendingPathComponent(WebsiteLayout.index))?.pages ?? []
    }

    private static func count(_ pages: [WebsitePage]) -> String {
        let counts = Dictionary(grouping: pages, by: \.status).mapValues(\.count)
        var text = "\(counts[.ok] ?? 0) salvate, \(counts[.notFound] ?? 0) non trovate (404), \(counts[.offsite] ?? 0) fuori dal sito"
        for (status, name) in [(WebsitePage.Status.redirect, "rinvii"), (.error, "con errori"), (.removed, "non più sul sito")] {
            if let count = counts[status] { text += ", \(count) \(name)" }
        }
        return text
    }

    private func list(_ title: String, _ lines: [String]) {
        say("  \(title): \(lines.count)")
        for line in lines.prefix(10) { say("    - \(line)") }
        if lines.count > 10 { say("    … e altri \(lines.count - 10)") }
    }

    // MARK: - Looking

    private static func date(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }

    private static func lastCopy(_ manifest: WebsiteManifest?) -> String {
        guard let manifest else { return "nessuna copia" }
        guard manifest.complete else { return CLIHandler.yellow("solo una copia PARZIALE del \(date(manifest.finishedAt))") }
        let whole = manifest.wholeCrawlAt ?? manifest.finishedAt
        return "ultima copia completa: \(date(whole))"
            + (manifest.isWholeCrawl ? "" : ", aggiornata in parte il \(date(manifest.finishedAt))")
    }

    private func status(_ arguments: [String]) throws {
        let arguments = try Arguments(arguments, names: 0...1, usage: "status [NOME]")
        let fresh = try freshConfig()
        for site in try sites(arguments.names, in: fresh) {
            let archive = try archive(site)
            let manifest = archive.currentManifest()
            say("\(CLIHandler.bold(site.name))  \(site.url.absoluteString)\(site.enabled ? "" : "  (sospeso)")")
            say("  Contenuti pubblici: \(Self.lastCopy(manifest))")
            if let manifest {
                say("  Pagine: \(Self.count(Self.pages(archive)))")
                say("  File: \(manifest.assets) · \(BackupEngine.formatBytes(UInt64(max(0, manifest.bytes)))) in tutto")
                list("Avvisi", manifest.warnings ?? [])
                list("Non letti", (manifest.failures ?? []).map { "\($0.url) (\($0.reason))" })
                if let robots = manifest.robots, robots.policy == .ownerOverride {
                    say("  robots.txt: divieti ignorati per scelta del proprietario, \(robots.ignored) richieste")
                }
                if manifest.complete { say("  Backup del Mac: \(describe(WebsiteProtection(archive, in: fresh, home: home), archive))") }
            }
            describeProgress(site, archive)
            describePanel(archive, in: fresh)
        }
    }

    private func describePanel(_ archive: WebsiteArchive, in config: Config) {
        guard let panel = WebsitePanel.read(in: archive.current) else {
            let isDamaged = WebsitePanel.isFolder(archive.current.appendingPathComponent(WebsiteLayout.panel).path)
            return say("  Impostazioni del pannello: " + (isDamaged ? CLIHandler.yellow("l'elenco è rovinato: importale di nuovo") : "non importate"))
        }
        let now = environment.boundary.now()
        say("  Impostazioni del pannello: \(panel.summary)")
        for section in panel.sections {
            say("    - \(section.section.title): \(WebsitePanel.describe(section, now: now))"
                + (section.notes.isEmpty ? "" : " (\(section.notes.joined(separator: "; ")))"))
        }
        if panel.toReenter > 0 { say("    Da reinserire: \(archive.current.path)/\(WebsiteLayout.panel)/\(WebsitePanel.reenter)") }
        if !config.savesEncrypted { say(CLIHandler.yellow("    Il backup del Mac non è cifrato: chi ha il disco può leggerle")) }
    }

    // MARK: - Control panel

    /// Reads a folder of this Mac: the site is not contacted.
    private func importPanel(_ arguments: [String]) throws {
        let usage = "import-panel <cartella> --site NOME [--confirm-unencrypted]"
        let arguments = try Arguments(arguments, names: 1...1, valued: ["--site"], switches: ["--confirm-unencrypted"], usage: usage)
        guard let name = arguments.values["--site"] else { throw CLIHandler.err("Uso: website \(usage)") }
        let fresh = try freshConfig()
        let archive = try archive(site(name, in: fresh))
        let panel: WebsitePanel
        do {
            panel = try WebsitePanelKit.importKit(at: URL(fileURLWithPath: ConfigDiscovery.expand(arguments.names[0], home: home)), into: archive,
                                                  isEncrypted: fresh.savesEncrypted, confirmed: arguments.switches.contains("--confirm-unencrypted"),
                                                  now: environment.boundary.now(), backupIsRunning: environment.gate.backupIsRunning)
        } catch WebsiteArchiveError.inUse {
            throw CLIHandler.err("La copia di «\(name)» è in corso: aspetta che finisca, o sospendila, e riprova")
        }
        say(CLIHandler.green("\(CLIHandler.bold(name)): impostazioni del pannello importate"))
        describePanel(archive, in: fresh)
        if !panel.refused.isEmpty { list("File rifiutati", panel.refused.map { "\($0.file): \($0.reason)" }) }
        if !panel.unknown.isEmpty { list("Non previsti dal kit, lasciati fuori", panel.unknown) }
        if panel.pictures > 0 { say("  Immagini: \(panel.pictures). Non posso leggerle: controlla che non mostrino password o dati di persone") }
        say("  La cartella del kit è rimasta com'era" + (panel.redactions.isEmpty ? "" : ", con i valori in chiaro: conservali al sicuro, poi eliminala"))
        if archive.currentManifest()?.complete == true {
            say("  Backup del Mac: \(describe(WebsiteProtection(archive, in: fresh, home: home), archive))")
        } else {
            say(CLIHandler.yellow("  Backup del Mac: entreranno con la prima copia completa del sito"))
        }
    }

    private func describeProgress(_ site: WebsiteSite, _ archive: WebsiteArchive) {
        let progress = archive.savedProgress(), isRunning = archive.isInUse
        if let drop = progress?.refusedDrop {
            say(CLIHandler.yellow("  Calo di pagine: trovate \(drop.found) invece di \(drop.previous), la copia precedente è rimasta."))
            say("    Se il sito si è davvero ridotto: website accept-drop \(site.name)")
        } else {
            say("  Calo di pagine: nessuno da confermare")
        }
        guard let progress, progress.refusedDrop == nil || isRunning else { return }
        if progress.readyToSwap {
            say("  Copia nuova: pronta, aspetta la fine del backup del Mac" + (isRunning ? "" : ". Per completarla: website backup \(site.name)"))
            return
        }
        say("  Copia \(isRunning ? "in corso" : "lasciata a metà"): \(progress.done.count) indirizzi letti, \(progress.queue.count) in coda")
        if let until = progress.retryAt, until > environment.boundary.now() { say("    Il sito chiede di aspettare fino al \(Self.date(until))") }
        if !isRunning { say("    Per continuare: website backup \(site.name) --resume") }
    }

    private func snapshot(_ name: String, at destination: URL) throws -> SnapshotInfo {
        guard let found = SnapshotCatalog.list(at: destination).first(where: { $0.name == name }) else {
            throw CLIHandler.err("Snapshot non trovato: \(name)")
        }
        if found.state == .incomplete { say(CLIHandler.yellow("Attenzione: \(name) è INCOMPLETO")) }
        return found
    }

    private func savedCopy(_ archive: WebsiteArchive, in snapshot: SnapshotInfo) throws -> URL {
        let folder = snapshot.url.appendingPathComponent(archive.relativePath(home: home))
        guard FileManager.default.fileExists(atPath: folder.path) else {
            throw CLIHandler.err("Lo snapshot \(snapshot.name) non contiene una copia di questo sito")
        }
        return folder
    }

    private func verify(_ arguments: [String]) throws {
        let arguments = try Arguments(arguments, names: 0...1, valued: ["--snapshot"], usage: "verify [NOME] [--snapshot S]")
        let sites = try sites(arguments.names, in: freshConfig())
        guard !sites.isEmpty else { return }
        let saved = try arguments.values["--snapshot"].map { try snapshot($0, at: destination()) }
        var failed: [String] = []
        for site in sites {
            do {
                let archive = try archive(site)
                let folder = try saved.map { try savedCopy(archive, in: $0) } ?? archive.current
                guard let manifest = WebsiteManifest.read(from: folder) else {
                    throw CLIHandler.err(FileManager.default.fileExists(atPath: folder.path)
                        ? "manca l'elenco dei file, o non è leggibile" : "nessuna copia da verificare")
                }
                let problems = try manifest.problems(in: folder)
                guard problems.isEmpty else {
                    list("\(site.name): file diversi dall'elenco", problems)
                    throw CLIHandler.err(saved == nil ? "copia rovinata"
                        : "copia mista o rovinata: il backup può averla letta mentre veniva sostituita. Usa un altro snapshot")
                }
                say(CLIHandler.green("\(site.name): \(manifest.files.count) file verificati, tutti come nell'elenco"))
                say("  Copia \(manifest.complete ? "completa" : "PARZIALE") del \(Self.date(manifest.finishedAt))")
            } catch {
                say(CLIHandler.red("\(site.name): \(error.localizedDescription)"))
                failed.append(site.name)
            }
        }
        if !failed.isEmpty { throw CLIHandler.err("Verifica non superata: \(failed.joined(separator: ", "))") }
    }

    private func diff(_ arguments: [String]) throws {
        let usage = "diff NOME --from S --to S"
        let arguments = try Arguments(arguments, names: 1...1, valued: ["--from", "--to"], usage: usage)
        guard let from = arguments.values["--from"], let to = arguments.values["--to"] else { throw CLIHandler.err("Uso: website \(usage)") }
        let archive = try archive(site(arguments.names[0], in: freshConfig()))
        let destination = try destination()
        let difference = try WebsiteDiff(from: savedCopy(archive, in: snapshot(from, at: destination)),
                                         to: savedCopy(archive, in: snapshot(to, at: destination)), adapters: environment.adapters)
        say("\(CLIHandler.bold(arguments.names[0])): da \(from) a \(to)")
        for page in difference.added { say(CLIHandler.green("  + \(page)")) }
        for page in difference.removed { say(CLIHandler.red("  - \(page)")) }
        for page in difference.changed { say(CLIHandler.yellow("  ~ \(page.url)") + "  (\(page.parts.joined(separator: ", ")))") }
        say("Pagine: \(difference.added.count) aggiunte, \(difference.removed.count) tolte, \(difference.changed.count) cambiate")
    }

    // MARK: - Reading a copy

    /// The site named, or the only one there is.
    private func oneSite(_ names: [String], in config: Config) throws -> WebsiteSite {
        if let name = names.first { return try site(name, in: config) }
        let sites = config.websiteSites().sites
        guard sites.count == 1 else {
            throw CLIHandler.err(sites.isEmpty ? "Nessun sito configurato (vedi: website add)" : "Ci sono \(sites.count) siti: indica il nome (vedi: website list)")
        }
        return sites[0]
    }

    /// The copy on this Mac, or the one inside a snapshot, which must be complete.
    private func savedCopy(_ archive: WebsiteArchive, snapshot name: String?) throws -> URL {
        guard let name else {
            guard archive.currentManifest() != nil else {
                throw CLIHandler.err("Su questo Mac non c'è una copia di questo sito. Se è in un backup: --snapshot NOME (vedi: snapshots)")
            }
            return archive.current
        }
        guard let found = SnapshotCatalog.list(at: try destination()).first(where: { $0.name == name }) else { throw CLIHandler.err("Snapshot non trovato: \(name)") }
        guard found.state == .complete else { throw CLIHandler.err("Lo snapshot \(name) non è completo: scegline un altro (vedi: snapshots)") }
        return try savedCopy(archive, in: found)
    }

    private func export(_ arguments: [String]) throws {
        let usage = "export [NOME] [--page PERCORSO | --section PERCORSO | --all] [--snapshot S] [--wxr] --to CARTELLA"
        let arguments = try Arguments(arguments, names: 0...1, valued: ["--page", "--section", "--snapshot", "--to"], switches: ["--all", "--wxr"], usage: usage)
        let (page, section) = (arguments.values["--page"], arguments.values["--section"])
        guard let target = arguments.values["--to"], !target.isEmpty,
              [page != nil, section != nil, arguments.switches.contains("--all")].filter({ $0 }).count <= 1 else { throw CLIHandler.err("Uso: website \(usage)") }
        let fresh = try freshConfig()
        let site = try oneSite(arguments.names, in: fresh), archive = try archive(site), snapshot = arguments.values["--snapshot"]
        let copy = try WebsiteCopy(savedCopy(archive, snapshot: snapshot))
        var options = WebsiteExport.Options(scope: page.map { .page($0) } ?? section.map { .section($0) } ?? .all, snapshot: snapshot,
                                            wordPress: arguments.switches.contains("--wxr"), now: environment.boundary.now(), version: environment.version)
        options.isCancelled = environment.isCancelled
        options.forbidden = [WebsiteArchive.root(home: home), URL(fileURLWithPath: fresh.destination.path)]
        let folder = URL(fileURLWithPath: ConfigDiscovery.expand(target, home: home)).standardizedFileURL
        let result = try WebsiteExport.write(copy, options, to: folder)
        say(CLIHandler.green("\(site.name): esportazione pronta in \(folder.path)"))
        say("  Pagine: \(result.pages) · File: \(result.files) · \(BackupEngine.formatBytes(UInt64(max(0, result.bytes))))")
        if result.unread > 0 { say(CLIHandler.yellow("  Pagine rovinate nella copia, non esportate: \(result.unread)")) }
        say("  Da dove cominciare: REBUILD.md. Che cosa manca: GAPS.md, \(result.gaps) voci")
        if let posts = result.posts {
            say(posts == 0 ? CLIHandler.yellow("  Nessun articolo riconosciuto: il file per WordPress non c'è") : "  Articoli per WordPress: \(posts), in \(WebsiteExport.wordPressFile) (sperimentale)")
        }
        if result.hasPanel { say(CLIHandler.yellow("  Contiene le impostazioni del pannello: non pubblicare la cartella «\(WebsiteLayout.panel)»")) }
        say("  Il sito non è stato contattato")
    }

    /// Until Ctrl-C, or until the app that started it is gone: `--parent` is its process.
    private func preview(_ arguments: [String]) throws {
        let arguments = try Arguments(arguments, names: 0...1, valued: ["--snapshot", "--parent"], usage: "preview [NOME] [--snapshot S]")
        let parent = arguments.values["--parent"].flatMap { Int32($0) }
        let site = try oneSite(arguments.names, in: freshConfig())
        let preview = try WebsitePreview(savedCopy(archive(site), snapshot: arguments.values["--snapshot"]))
        try preview.start()
        defer { preview.stop() }
        say("\(CLIHandler.bold(site.name)): anteprima su \(preview.address.absoluteString)")
        say("Solo su questo Mac, senza script e senza contattare il sito. Per chiuderla: Ctrl-C")
        // The app reads the address from a pipe, which is not written at every line.
        fflush(stdout)
        while !environment.isCancelled(), parent.map({ getppid() == $0 }) ?? true { Thread.sleep(forTimeInterval: 0.2) }
    }

    // MARK: - Schedule

    private func schedule(_ arguments: [String]) throws {
        let usage = "schedule on|off|show"
        let action = try Arguments(arguments, names: 0...1, usage: usage).names.first ?? "show"
        switch action {
        case "on":
            guard let cadence = try WebsiteAgent.cadence(of: freshConfig().websiteSites().sites) else {
                throw CLIHandler.err("Nessun sito attivo da copiare in automatico (vedi: website list)")
            }
            do { try agent.install(cadence) } catch WebsiteArchiveError.inUse {
                throw CLIHandler.err("La copia automatica è in corso adesso: riprova quando ha finito")
            }
            say(CLIHandler.green("Copia automatica dei siti: \(Self.moment(cadence)), solo con l'alimentatore collegato"))
        case "off":
            try agent.remove()
            say(CLIHandler.green("Copia automatica dei siti disattivata"))
        case "show":
            guard let installed = agent.installed() else { return say("Copia automatica dei siti: non attiva") }
            say("Copia automatica dei siti: \(Self.moment(installed.cadence)), solo con l'alimentatore collegato")
            if !installed.isLoaded { say(CLIHandler.yellow("macOS non l'ha caricata: esegui di nuovo website schedule on")) }
            if let wanted = WebsiteAgent.cadence(of: try freshConfig().websiteSites().sites), wanted != installed.cadence {
                say(CLIHandler.yellow("Le impostazioni chiedono «\(Self.describe(wanted))»: esegui di nuovo website schedule on"))
            }
        default: throw CLIHandler.err("Uso: website \(usage)")
        }
    }

    private static func moment(_ cadence: WebsiteSchedule) -> String {
        switch cadence {
        case .weekly: return "ogni domenica alle 3:00"
        case .monthly: return "il primo del mese alle 3:00"
        case .daily, .manual: return "ogni giorno alle 3:00"
        }
    }
}
