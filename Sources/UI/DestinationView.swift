import Cocoa
import SwiftUI

/// "Disco di backup" (4.4): where the backups go, and moving them to another disk or to a NAS.
/// NAS are found on the local network by themselves; their shared folders are chosen in macOS's
/// own window, which also asks for the password and keeps it in the Keychain.
final class DestinationModel: ObservableObject {
    enum Step: Equatable {
        case choose
        case confirm
        case working(String)
        case done(String)
        case failed(String)
    }

    struct Place: Identifiable, Equatable {
        let folder: URL
        let share: NetworkShare?
        var id: String { folder.path }
        var name: String { share?.label ?? folder.lastPathComponent }
        var symbol: String { share == nil ? "externaldrive.fill" : "server.rack" }
    }

    @Published var step: Step = .choose
    @Published private(set) var disks: [Place] = []
    @Published private(set) var shares: [Place] = []
    @Published var address = ""
    @Published private(set) var connecting: String?
    @Published private(set) var connectError: String?
    @Published private(set) var selected: Place?
    @Published private(set) var inspection: DestinationMove.Inspection?
    @Published var choice: DestinationMove.Choice = .copyHistory
    @Published var password = ""
    @Published private(set) var copied: UInt64 = 0
    @Published private(set) var total: UInt64 = 0
    /// Moving or copying: the window may close, the work goes on and an update must wait.
    @Published private(set) var busy = false

    let browser = NASBrowser()
    let currentConfig: () -> Config?
    var onDone: ((Config) -> Void)?
    private var cancelRequested = false

    init(currentConfig: @escaping () -> Config?) {
        self.currentConfig = currentConfig
        refresh()
        browser.start()
    }

    deinit { browser.stop() }

    var current: String {
        guard let config = currentConfig() else { return "Nessun posto scelto" }
        if let share = config.encryption.networkShare { return "NAS · " + share.label }
        return "Disco · " + config.diskURL.lastPathComponent
    }

    /// The current password opens the current backups; it is asked only when it cannot be read
    /// (read off the main thread when a place is chosen, never while SwiftUI renders).
    @Published private(set) var needsPassword = false

    func refresh() {
        let currentFolder = currentConfig()?.diskURL.standardized.path
        let mounted = NAS.systemMountedShares()
        let keys: [URLResourceKey] = [.volumeIsInternalKey, .volumeIsReadOnlyKey, .volumeIsLocalKey]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        disks = volumes.compactMap { url -> Place? in
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard url.path.hasPrefix("/Volumes/"), values?.volumeIsInternal != true, values?.volumeIsReadOnly != true,
                  values?.volumeIsLocal != false, !url.lastPathComponent.hasPrefix(AppIdentity.name + "-"),
                  url.standardized.path != currentFolder else { return nil }
            return Place(folder: url, share: nil)
        }
        shares = mounted.filter { $0.mountPoint.standardized.path != currentFolder }
            .map { Place(folder: $0.mountPoint, share: $0.share) }
    }

    func connect(host: String) {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, connecting == nil else { return }
        connecting = host
        connectError = nil
        NAS.connectInteractively(host: host) { [weak self] point, error in
            guard let self else { return }
            self.connecting = nil
            self.refresh()
            if let point, let place = self.shares.first(where: { $0.folder.standardized.path == point.standardized.path }) {
                NAS.markMountedByApp(place.share)
                self.select(place)
            } else if let error {
                self.connectError = "Collegamento non riuscito: \(error)"
            }
        }
    }

    func select(_ place: Place) {
        selected = place
        inspection = nil
        step = .confirm
        let config = currentConfig()
        DispatchQueue.global(qos: .userInitiated).async { [weak self, place, config] in
            let found = DestinationMove.inspect(folder: place.folder, current: config)
            let known = config?.encryption.setup.flatMap { EncryptedStore.readPassword(for: $0) } != nil
            DispatchQueue.main.async { [weak self, found, known] in
                guard let self, self.selected == place else { return }
                self.needsPassword = !known
                self.inspection = found
                self.choice = found.choices.first ?? .startFresh
            }
        }
    }

    func back() {
        guard !busy else { return }
        selected = nil
        inspection = nil
        step = .choose
        refresh()
    }

    func start() {
        guard let place = selected, let config = currentConfig(), !busy, !AppReplacement.inProgress else { return }
        guard !EncryptedStore.compactionRunning else {
            step = .failed("Sto recuperando spazio sul disco di backup: riprova tra qualche minuto.")
            return
        }
        let typed = password
        let pass = typed.isEmpty ? config.encryption.setup.flatMap { EncryptedStore.readPassword(for: $0) } : typed
        guard let pass, !pass.isEmpty else { step = .failed("Serve la password dei backup."); return }
        let choice = self.choice
        busy = true
        cancelRequested = false
        copied = 0
        total = inspection?.historyBytes ?? 0
        step = .working(choice == .copyHistory ? "Copio tutti i backup su \(place.name)…" : "Preparo i backup su \(place.name)…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self, place, config, pass, choice] in
            do {
                let updated = try DestinationMove.apply(choice, folder: place.folder, share: place.share, config: config,
                                                        password: pass,
                                                        progress: { done, all in
                                                            DispatchQueue.main.async { [weak self] in self?.copied = done; self?.total = all }
                                                        },
                                                        cancelled: { [weak self] in self?.cancelRequested == true })
                DispatchQueue.main.async { [weak self, updated] in
                    guard let self else { return }
                    self.busy = false
                    self.password = ""
                    self.step = .done(choice == .startFresh
                        ? "Da ora i backup vanno su \(place.name). Quelli vecchi restano sul disco di prima."
                        : "Da ora i backup vanno su \(place.name), con tutto lo storico. Il disco di prima resta com'era.")
                    self.onDone?(updated)
                }
            } catch {
                DispatchQueue.main.async { [weak self, error] in
                    self?.busy = false
                    self?.step = .failed(error.localizedDescription)
                }
            }
        }
    }

    func cancel() { cancelRequested = true }

    /// For `render-destination` only: shows a step with sample content, touching nothing.
    func preview(_ step: Step, place: Place?, inspection: DestinationMove.Inspection?, disks: [Place], shares: [Place]) {
        self.step = step
        self.selected = place
        self.inspection = inspection
        self.choice = inspection?.choices.first ?? .startFresh
        self.disks = disks
        self.shares = shares
        if case .working = step { busy = true; copied = 412 * 1_073_741_824; total = 1_030 * 1_073_741_824 }
    }

    var fraction: Double { total > 0 ? min(1, Double(copied) / Double(total)) : 0 }
}

struct DestinationView: View {
    @ObservedObject var model: DestinationModel
    @ObservedObject var browser: NASBrowser

    init(model: DestinationModel) {
        self.model = model
        self.browser = model.browser
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive.connected.to.line.below.fill").font(.system(size: 26)).foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Disco di backup").font(.title2.weight(.bold))
                    Text("Ora: \(model.current)").foregroundColor(.secondary)
                }
            }
            Divider()
            switch model.step {
            case .choose: chooser
            case .confirm: confirmation
            case .working(let text): working(text)
            case .done(let text): finished(text)
            case .failed(let text):
                Label(text, systemImage: "xmark.octagon").foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
                Spacer()
                HStack { Spacer(); Button("Indietro") { model.back() }.keyboardShortcut(.cancelAction) }
            }
        }
        .padding(24)
        .frame(width: 600, height: 560)
    }

    // MARK: - Choose

    private var chooser: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                section("Dischi collegati", empty: model.disks.isEmpty ? "Nessun altro disco collegato." : nil) {
                    ForEach(model.disks) { place in row(place) }
                }
                section("NAS collegati", empty: model.shares.isEmpty && browser.names.isEmpty ? "Nessun NAS trovato sulla rete." : nil) {
                    ForEach(model.shares) { place in row(place) }
                    ForEach(browser.names, id: \.self) { name in
                        HStack {
                            Image(systemName: "server.rack").foregroundColor(.secondary).frame(width: 22)
                            Text(name)
                            Spacer()
                            if model.connecting == NASBrowser.host(forService: name) { ProgressView().controlSize(.small) }
                            Button("Collega…") { model.connect(host: NASBrowser.host(forService: name)) }
                                .disabled(model.connecting != nil)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Indirizzo del NAS").font(.headline)
                    HStack {
                        TextField("nome o indirizzo, per esempio unas.local o 192.168.1.20", text: $model.address)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { model.connect(host: model.address) }
                        Button("Collega…") { model.connect(host: model.address) }
                            .disabled(model.address.trimmingCharacters(in: .whitespaces).isEmpty || model.connecting != nil)
                    }
                    Text("macOS chiede nome utente e password del NAS e mostra le sue cartelle condivise. Scegli «Ricorda la password nel Portachiavi»: serve ai backup notturni.")
                        .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let error = model.connectError {
                        Text(error).font(.caption).foregroundColor(.orange)
                    }
                }
            }
        }
        .onAppear { model.refresh() }
    }

    private func section<Content: View>(_ title: String, empty: String?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Aggiorna l'elenco")
            }
            content()
            if let empty { Text(empty).font(.callout).foregroundColor(.secondary) }
        }
    }

    private func row(_ place: DestinationModel.Place) -> some View {
        HStack {
            Image(systemName: place.symbol).foregroundColor(.accentColor).frame(width: 22)
            Text(place.name)
            Spacer()
            Button("Usa questo") { model.select(place) }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Confirm

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let place = model.selected {
                Label(place.name, systemImage: place.symbol).font(.headline)
            }
            if let inspection = model.inspection {
                if inspection.choices.isEmpty {
                    Text("Qui non posso mettere i backup.").foregroundColor(.secondary)
                } else {
                    Picker("", selection: $model.choice) {
                        ForEach(inspection.choices, id: \.self) { choice in
                            Text(title(choice, inspection)).tag(choice)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    Text(explanation(model.choice, inspection))
                        .font(.callout).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    if inspection.freeBytes > 0 {
                        Text("Spazio libero: \(Fmt.formatBytes(inspection.freeBytes))")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                if model.needsPassword || model.choice == .useExisting {
                    SecureField(model.choice == .useExisting ? "Password dei backup che sono lì (vuoto = quella attuale)"
                                                             : "Password dei backup", text: $model.password)
                        .textFieldStyle(.roundedBorder)
                }
            } else {
                HStack { ProgressView().controlSize(.small); Text("Guardo cosa c'è…") }
            }
            Spacer()
            HStack {
                Button("Indietro") { model.back() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(actionTitle(model.choice)) { model.start() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(model.inspection?.choices.isEmpty != false)
            }
        }
    }

    private func actionTitle(_ choice: DestinationMove.Choice) -> String {
        switch choice {
        case .copyHistory: return "Sposta i backup qui"
        case .useExisting: return "Usa questi backup"
        case .startFresh: return "Usa questo posto"
        }
    }

    private func title(_ choice: DestinationMove.Choice, _ inspection: DestinationMove.Inspection) -> String {
        switch choice {
        case .copyHistory: return "Porta qui tutti i backup (\(Fmt.formatBytes(inspection.historyBytes)))"
        case .useExisting: return "Usa i backup che ci sono già"
        case .startFresh: return "Inizia qui da capo"
        }
    }

    private func explanation(_ choice: DestinationMove.Choice, _ inspection: DestinationMove.Inspection) -> String {
        switch choice {
        case .copyHistory:
            let resume = inspection.partialCopy ? " Riprendo la copia interrotta da dove era arrivata." : ""
            return "Copio tutto lo storico con la stessa password; i backup restano fermi finché non ho finito e controllato la copia. Su un NAS possono servire ore: puoi chiudere questa finestra."
                + resume + " Il disco di prima non viene toccato."
        case .useExisting:
            return "Qui c'è già un backup di MacBackup4Dev: lo apro e i prossimi backup continuano da lì."
        case .startFresh:
            return "Un backup nuovo e vuoto, con la stessa password. Il primo backup è completo e richiede più tempo; lo storico resta sul disco di prima."
        }
    }

    // MARK: - Working and done

    private func working(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(text)
            if model.total > 0 {
                ProgressView(value: model.fraction)
                Text("\(Fmt.formatBytes(model.copied)) di \(Fmt.formatBytes(model.total))")
                    .font(.caption).foregroundColor(.secondary).monospacedDigit()
            } else {
                ProgressView().controlSize(.small)
            }
            Text("Puoi chiudere la finestra: continuo da solo e ti avviso quando ho finito.")
                .font(.caption).foregroundColor(.secondary)
            Spacer()
            HStack {
                Spacer()
                if model.choice == .copyHistory { Button("Interrompi la copia") { model.cancel() } }
            }
        }
    }

    private func finished(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(text, systemImage: "checkmark.circle.fill").foregroundColor(.green).fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
    }
}

final class DestinationWindowController: NSWindowController {
    init(model: DestinationModel) {
        let window = NSWindow(contentViewController: NSHostingController(rootView: DestinationView(model: model)))
        window.styleMask = [.titled, .closable]
        window.title = "Disco di backup"
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
