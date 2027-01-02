import AppKit

/// "Siti web": every configured site with its own state and actions. The settings are changed by the
/// same commands as the CLI, on a copy read at that moment; the copies run in a process of their own.
/// Published values change on the main thread; files are read on `background`.
final class WebsitesModel: ObservableObject {
    /// Everything outside, replaced by the tests.
    struct Environment {
        var config = Config.defaultPath
        var home = AppIdentity.home
        var agent = WebsiteAgent(home: AppIdentity.home)
        var launch: WebsiteProcess.Launch = WebsiteProcess.launch
        var preview: WebsiteProcess.Preview = WebsiteProcess.preview
        var stop: (Int32) -> Void = WebsiteProcess.stop
        var browse: (URL) -> Void = { NSWorkspace.shared.open($0) }
        var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        /// Where to put an export; nil when the user changes their mind.
        var chooseFolder: () -> URL? = WebsitesModel.askFolder
        var power: () -> PowerSource = PowerGate.currentSource
        var now: () -> Date = { Date() }
        /// The app is being replaced and quits in seconds.
        var isReplacingApp: () -> Bool = { AppReplacement.inProgress }
        var background: (@escaping () -> Void) -> Void
        var main: (@escaping () -> Void) -> Void = { work in DispatchQueue.main.async { work() } }

        init() {
            let queue = DispatchQueue(label: "com.roberdan.macbackup4dev.websites", qos: .utility)
            background = { work in queue.async { work() } }
        }
    }

    struct Draft: Equatable { var url = ""; var name = ""; var schedule = WebsiteSchedule.weekly }

    struct Export: Equatable {
        enum Part { case all, section, page }
        var site: String
        var part = Part.all
        /// `/blog`, or the whole address.
        var path = ""
        var wordPress = false
        var isReady: Bool { part == .all || !path.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    enum ExportState: Equatable { case running, done(URL), failed(String) }
    enum PreviewState: Equatable { case starting, open(URL), failed(String) }

    @Published private(set) var sites: [WebsiteOverview] = []
    @Published private(set) var isLoaded = false
    /// What the user must know about the last action.
    @Published var message: String?
    /// Some site wants automatic copies and the Mac does not make them.
    @Published private(set) var isAutomaticOff = false
    @Published private(set) var isChanging = false
    @Published var draft: Draft?
    /// The site whose removal is being confirmed.
    @Published var removing: String?
    @Published var deletesCopy = false
    @Published var acceptingDrop: String?

    /// The export being prepared.
    @Published var export: Export?
    @Published private(set) var exports: [String: ExportState] = [:]
    @Published private(set) var previews: [String: PreviewState] = [:]

    var onChange: (() -> Void)?

    private let environment: Environment
    private let reader = WebsiteOverviewReader()   // only on `background`
    private var catchUp = WebsiteCatchUp()
    /// Copies started here and not finished yet.
    private var started: [String: Int32] = [:]
    private var suspended: Set<String> = []
    private var previewing: [String: Int32] = [:]
    private var errors: [String: String] = [:]
    private var isReading = false
    private var readAgain = false
    /// A change of frequency waits for the scheduled copy to end.
    private var owesSync = false
    private var isJobLoaded = true

    init(environment: Environment = Environment()) { self.environment = environment }

    // MARK: - Reading

    var isCopying: Bool { !started.isEmpty || sites.contains(where: \.isRunning) }

    /// A process of this very bundle is at work: the app must not be replaced. A preview does not count,
    /// it only reads and ends with the app.
    var holdsTheApp: Bool { isCopying || exports.values.contains(.running) }

    /// The small line of the menu.
    var menuLine: String? {
        let names = sites.filter { $0.needsAttention(now: environment.now()) }.map(\.name)
        guard let first = names.first else { return nil }
        return names.count == 1 ? "Siti web: «\(first)» richiede attenzione" : "Siti web: \(names.count) richiedono attenzione"
    }

    /// `askingLaunchd`: also whether macOS really loaded the job, which costs a process.
    func refresh(askingLaunchd: Bool = false, then next: (() -> Void)? = nil) {
        guard !isReading || askingLaunchd || next != nil else { readAgain = true; return }
        isReading = true
        let environment = environment, reader = reader
        environment.background { [weak self] in
            // A file that cannot be read now leaves the list as it is.
            let config = FileManager.default.fileExists(atPath: environment.config.path) ? try? Config.load(from: environment.config) : nil
            let sites = config.map { reader.read($0, home: environment.home, now: environment.now()) }
            let wanted = config.flatMap { WebsiteAgent.cadence(of: $0.websiteSites().sites) }
            let installed = environment.agent.installedCadence
            let isJobLoaded = askingLaunchd && installed != nil ? environment.agent.installed()?.isLoaded : nil
            environment.main { [weak self] in
                guard let self else { return }
                self.isReading = false
                if let isJobLoaded { self.isJobLoaded = isJobLoaded }
                if let sites { self.apply(sites) }
                let isOff = wanted != nil && (installed == nil || !self.isJobLoaded)
                if self.isAutomaticOff != isOff { self.isAutomaticOff = isOff }
                self.isLoaded = true
                self.onChange?()
                next?()
                if self.readAgain { self.readAgain = false; self.refresh() }
            }
        }
    }

    private func apply(_ found: [WebsiteOverview]) {
        var found = found
        for index in found.indices {
            if started[found[index].name] != nil, !found[index].isRunning {
                // Started a moment ago: what the files say is the state before it.
                found[index].isRunning = true
                found[index].activity = .none
            }
            if !found[index].isRunning { found[index].lastError = errors[found[index].name] }
        }
        if sites != found { sites = found }
    }

    // MARK: - Copies

    func copy(_ site: WebsiteOverview) { start(site.name, site.canResume ? .resume : .copy) }

    func acceptDrop(_ name: String) {
        acceptingDrop = nil
        start(name, .acceptDrop)
    }

    private func start(_ name: String, _ request: WebsiteProcess.Request) {
        guard started[name] == nil, sites.first(where: { $0.name == name })?.isRunning != true else { return }
        guard !environment.isReplacingApp() else { message = "L'app si sta aggiornando: riprova fra un minuto."; return }
        errors[name] = nil
        message = nil
        do {
            started[name] = try environment.launch(request.arguments(name)) { [weak self, environment] status, text in
                environment.main { [weak self] in self?.ended(name, status, text) }
            }
            Log.info("Website \(name): copy started by the app (\(request))")
        } catch {
            errors[name] = "La copia non è partita: \(error.localizedDescription)"
        }
        apply(sites)
        refresh()
    }

    private func ended(_ name: String, _ status: Int32, _ text: String) {
        started[name] = nil
        let wasSuspended = suspended.remove(name) != nil
        // Asked to stop before it could even listen: written again, the start had cleared it.
        if wasSuspended { markSuspended(name) }
        else if status != 0 {
            Log.error("Website \(name): the copy ended with \(status)")
            errors[name] = text.isEmpty ? "La copia si è chiusa all'improvviso (codice \(status)). «Esegui ora» riprende da dove era arrivata." : text
        }
        refresh()
    }

    func suspend(_ site: WebsiteOverview) {
        guard let pid = started[site.name] ?? site.owner else {
            message = "Non trovo il processo che sta copiando «\(site.name)»: riprova fra qualche secondo."
            return
        }
        if started[site.name] != nil { suspended.insert(site.name) }
        markSuspended(site.name)
        environment.stop(pid)
        Log.info("Website \(site.name): asked to stop (pid \(pid))")
        refresh()
    }

    private func markSuspended(_ name: String) {
        let environment = environment
        environment.background {
            guard let site = try? Config.load(from: environment.config).websites.first(where: { $0.name == name })?.site() else { return }
            try? WebsiteArchive(siteID: site.siteID, root: WebsiteArchive.root(home: environment.home)).setPausedByUser(true)
        }
    }

    /// At every poll of the menu app: reads the state again and, when the Mac is idle, makes up for an
    /// automatic copy that could not start.
    func poll(isMacIdle: Bool) {
        refresh { [weak self] in
            if let self, self.owesSync, !self.isCopying { self.change(.ifOn) }
            guard let self, !self.environment.isReplacingApp(), self.started.isEmpty, !self.sites.isEmpty,
                  let name = self.catchUp.next(self.sites, isOn: self.environment.agent.installedCadence != nil, isIdle: isMacIdle,
                                               power: self.environment.power, now: self.environment.now()) else { return }
            Log.info("Website \(name): the last copy is old, the automatic one did not run: starting it now")
            self.start(name, .catchUp)
        }
    }

    // MARK: - Reading a copy

    static func askFolder() -> URL? {
        let panel = NSOpenPanel()
        (panel.canChooseFiles, panel.canChooseDirectories, panel.canCreateDirectories) = (false, true, true)
        panel.message = "Dove metto la cartella per ricostruire?"
        panel.prompt = "Esporta qui"
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// `demo-ricostruire-2027-01-31`, or with a number: an export never writes over another.
    static func exportFolder(_ name: String, in folder: URL, now: Date) -> URL {
        let base = "\(name)-ricostruire-\(now.formatted(.iso8601.year().month().day()))"
        var info = stat(), number = 1
        while true {
            let url = folder.appendingPathComponent(number == 1 ? base : "\(base)-\(number)")
            if lstat(url.path, &info) != 0 { return url }
            number += 1
        }
    }

    func startExport() {
        guard let export, export.isReady, exports[export.site] != .running else { return }
        guard !environment.isReplacingApp() else { message = "L'app si sta aggiornando: riprova fra un minuto."; return }
        guard let folder = environment.chooseFolder() else { return }
        let name = export.site, target = Self.exportFolder(name, in: folder, now: environment.now())
        let path = export.path.trimmingCharacters(in: .whitespaces)
        var arguments = ["website", "export", name]
        switch export.part {
        case .all: arguments.append("--all")
        case .section: arguments += ["--section", path]
        case .page: arguments += ["--page", path]
        }
        if export.wordPress { arguments.append("--wxr") }
        exports[name] = .running
        do {
            _ = try environment.launch(arguments + ["--to", target.path]) { [weak self, environment] status, text in
                environment.main { [weak self] in
                    guard let self else { return }
                    self.exports[name] = status == 0 ? .done(target) : .failed(text.isEmpty ? "Esportazione non riuscita (codice \(status))" : text)
                    if status == 0 { environment.reveal(target) }
                }
            }
            self.export = nil
        } catch { exports[name] = .failed("L'esportazione non è partita: \(error.localizedDescription)") }
    }

    func reveal(_ folder: URL) { environment.reveal(folder) }

    /// Opens the browser; a preview already there is only shown again.
    func openPreview(_ name: String) {
        switch previews[name] {
        case .open(let address): return environment.browse(address)
        case .starting: return
        case .failed, nil: break
        }
        guard !environment.isReplacingApp() else { message = "L'app si sta aggiornando: riprova fra un minuto."; return }
        previews[name] = .starting
        do {
            previewing[name] = try environment.preview(["website", "preview", name], { [weak self, environment] address in
                environment.main { [weak self] in
                    guard let self, self.previews[name] == .starting else { return }
                    self.previews[name] = .open(address)
                    environment.browse(address)
                }
            }, { [weak self, environment] status, text in
                environment.main { [weak self] in
                    self?.previewing[name] = nil
                    self?.previews[name] = status == 0 || self?.previews[name] == nil ? nil : .failed(text.isEmpty ? "L'anteprima si è chiusa (codice \(status))" : text)
                }
            })
        } catch { previews[name] = .failed("L'anteprima non è partita: \(error.localizedDescription)") }
    }

    func closePreview(_ name: String) {
        guard let pid = previewing[name] else { return }
        environment.stop(pid)
    }

    // MARK: - Settings

    private func command() -> WebsiteCommand {
        let config = environment.config
        var command = WebsiteCommand(config: config, home: environment.home,
                                     destination: { throw CLIHandler.err("Non serve il disco di backup") })
        command.environment.gate = WebsiteSwapGate(backupIsRunning: {
            WebsiteSwapGate.macBackupIsRunning(destination: (try? Config.load(from: config))?.destination.path)
        })
        command.agent = environment.agent
        command.say = { _ in }
        command.notify = { _, _ in }
        return command
    }

    private enum JobChange { case none, ifOn, turnOn }

    /// One change at a time, off the main thread, then the job follows the settings. `done` runs only if
    /// the settings were written: a job that cannot change now does not undo them.
    private func change(_ job: JobChange, _ body: @escaping (WebsiteCommand) throws -> Void = { _ in }, done: @escaping () -> Void = {}) {
        guard !isChanging else { return }
        guard !environment.isReplacingApp() else { message = "L'app si sta aggiornando: riprova fra un minuto."; return }
        isChanging = true
        let command = command(), environment = environment
        environment.background { [weak self] in
            let failure = Self.failure { try body(command) }
            let jobFailure = failure != nil ? nil : Self.failure {
                guard job == .turnOn || (job == .ifOn && command.agent.installedCadence != nil) else { return }
                try command.agent.sync(with: Config.load(from: command.config).websiteSites().sites)
            }
            environment.main { [weak self] in
                guard let self else { return }
                self.isChanging = false
                self.message = failure?.localizedDescription
                if failure == nil {
                    self.owesSync = jobFailure as? WebsiteArchiveError == .inUse
                    if self.owesSync { self.message = "Una copia automatica è in corso: la nuova frequenza vale appena finisce." }
                    else if let jobFailure { self.message = "Impostazione salvata, ma la copia automatica non è attiva: \(jobFailure.localizedDescription)" }
                    done()
                }
                self.refresh(askingLaunchd: true)
            }
        }
    }

    private static func failure(_ body: () throws -> Void) -> Error? {
        do { try body(); return nil } catch { return error }
    }

    /// "Attiva": the sites already say how often.
    func turnAutomaticOn() { change(.turnOn) }

    func setSchedule(_ schedule: WebsiteSchedule, for name: String) {
        // Switching one site off must not switch the job on for the others.
        change(schedule == .manual ? .ifOn : .turnOn, { try Self.write(schedule, for: name, $0) })
    }

    private static func write(_ schedule: WebsiteSchedule, for name: String, _ command: WebsiteCommand) throws {
        try command.changeConfig { config in
            guard let index = config.websites.firstIndex(where: { $0.name == name }) else {
                throw CLIHandler.err("«\(name)» non è più fra i siti")
            }
            config.websites[index].schedule = schedule.rawValue
            if schedule != .manual { config.websites[index].enabled = true }
        }
    }

    /// `example.com` is enough: the rest of the address is always the same.
    static func website(_ draft: Draft) throws -> WebsiteConfig {
        let text = draft.url.trimmingCharacters(in: .whitespacesAndNewlines)
        var website = WebsiteConfig(name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
                                    url: text.isEmpty || text.contains("://") ? text : "https://" + text)
        if website.name.isEmpty { website.name = try WebsiteCommand.name(for: website.url) }
        _ = try website.site()
        return website
    }

    /// Writes the settings and nothing else: the site is not contacted.
    func add() {
        guard let draft else { return }
        let website: WebsiteConfig
        do { website = try Self.website(draft) } catch { message = error.localizedDescription; return }
        change(draft.schedule == .manual ? .ifOn : .turnOn, { command in
            try command.run(["add", website.url, "--name", website.name])
            if draft.schedule.rawValue != website.schedule { try Self.write(draft.schedule, for: website.name, command) }
        }, done: { [weak self] in self?.draft = nil })
    }

    func askToRemove(_ name: String?) {
        removing = name
        deletesCopy = false
        if name != nil { export = nil }
    }

    func remove() {
        guard let name = removing else { return }
        guard started[name] == nil, sites.first(where: { $0.name == name })?.isRunning != true else {
            message = "La copia di «\(name)» è in corso: sospendila prima di rimuovere il sito."
            return
        }
        let deletesCopy = deletesCopy
        // The job may have no site left, or may start less often.
        change(.ifOn, { try $0.run(["remove", name] + (deletesCopy ? ["--delete-archive", "--yes"] : [])) }, done: { [weak self] in
            self?.errors[name] = nil
            self?.exports[name] = nil
            self?.closePreview(name)
            self?.askToRemove(nil)
        })
    }
}
