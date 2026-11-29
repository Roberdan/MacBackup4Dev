import Cocoa
import SwiftUI

/// First launch (4.0): find the developer environment, let the user choose, pick the disk
/// and the schedule, start the first backup. Or, on a new Mac, go straight to the guided
/// restore from an existing backup.
final class OnboardingModel: ObservableObject {
    enum Step: Int { case welcome, choose, disk, schedule, summary }
    enum Schedule: String, CaseIterable, Identifiable {
        case hourly = "Ogni ora", sixHours = "Ogni 6 ore", nightly = "Ogni notte alle 2", manual = "Solo quando lo chiedo"
        var id: String { rawValue }
        /// Encoding used by AppDelegate.handleSetSchedule (minutes, or -hour for nightly).
        var option: Int?? {
            switch self {
            case .hourly: return .some(60)
            case .sixHours: return .some(360)
            case .nightly: return .some(-2)
            case .manual: return .some(nil)
            }
        }
    }

    @Published var step: Step = .welcome
    @Published var scanning = false
    @Published var scan = DevScan()
    @Published var selected: Set<String> = []
    @Published var volumes: [URL] = []
    @Published var volume: URL?
    @Published var schedule: Schedule = .hourly
    @Published var preparing = false
    /// Backups found on connected disks (for "Questo è un Mac nuovo").
    @Published var existingBackups: [(volume: String, backupDir: URL, snapshots: [String])] = []
    /// Encrypted backups found on connected disks (container path, volume name, disk name).
    @Published var encryptedBackups: [(container: String, volume: String, disk: String)] = []
    @Published var typedKey = ""
    @Published var keyError = ""
    @Published var password = ""
    @Published var confirm = ""

    /// NAS on the local network: the backups can go to one of its shared folders (4.4).
    let nasBrowser = NASBrowser()
    @Published var nasAddress = ""
    @Published var nasConnecting: String?
    @Published var nasError = ""

    func connectNAS(_ host: String) {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, nasConnecting == nil else { return }
        nasConnecting = host
        nasError = ""
        NAS.connectInteractively(host: host) { [weak self] point, error in
            guard let self else { return }
            self.nasConnecting = nil
            self.refreshDisks()
            if let point {
                NAS.markMountedByApp(NAS.share(at: point))
                self.volume = self.volumes.first { $0.standardized.path == point.standardized.path } ?? self.volume
            } else if let error {
                self.nasError = "Collegamento non riuscito: \(error)"
            }
        }
    }

    var onFinish: ((Config, Int??) -> Void)?
    var onRestoreNewMac: ((URL) -> Void)?
    /// New Mac: the adopted store becomes this Mac's backup (so it keeps backing up into it).
    var onAdopted: ((Config) -> Void)?

    func refreshDisks() {
        let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeNameKey],
                                                         options: [.skipHiddenVolumes]) ?? []
        volumes = vols.filter { $0.path.hasPrefix("/Volumes/") && $0.path != "/" }
        if volume == nil || !volumes.contains(volume!) { volume = volumes.first }
        existingBackups = RestoreEngine.findBackupSnapshots()
        encryptedBackups = volumes.compactMap { vol in
            let container = vol.appendingPathComponent(EncryptedStore.imageName).path
            guard FileManager.default.fileExists(atPath: container),
                  let name = EncryptedStore.volumeName(ofContainer: container) else { return nil }
            return (container, name, vol.lastPathComponent)
        }
    }

    /// New Mac: opens the encrypted backup with the recovery key and goes to the restore.
    func openEncrypted(_ found: (container: String, volume: String, disk: String)) {
        keyError = ""
        let key = typedKey
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let setup = try EncryptedStore.adopt(container: found.container, volume: found.volume, password: key)
                // Same folders and databases as the last complete backup of the old Mac.
                let dest = URL(fileURLWithPath: setup.destination)
                let manifest = SnapshotCatalog.latestComplete(at: dest).flatMap { SnapshotManifest.read(from: $0.url) }
                var config = Config(source: SourceConfig(paths: manifest?.sources ?? []),
                                    destination: DestinationConfig(path: setup.destination),
                                    exclude: ExcludeConfig(patterns: defaultExcludePatterns),
                                    retention: RetentionConfig())
                config.encryption = EncryptionConfig(container: setup.container, volume: setup.volume,
                                                     share: NAS.share(at: URL(fileURLWithPath: setup.container).deletingLastPathComponent())?.url ?? "")
                config.databases.postgres = manifest?.databases.filter { $0.kind == "postgres" }.map(\.source) ?? []
                DispatchQueue.main.async {
                    self.typedKey = ""
                    self.onAdopted?(config)
                    self.onRestoreNewMac?(dest)
                }
            } catch {
                DispatchQueue.main.async { self.keyError = error.localizedDescription }
            }
        }
    }

    func startScan() {
        scanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let result = DevEnvironment.scan()
            DispatchQueue.main.async {
                self.scan = result
                // The backup is encrypted: credentials are proposed too (that is what makes a
                // new Mac fast), still one checkbox each.
                self.selected = result.defaultSelection.union(result.allItems.filter(\.sensitive).map(\.id))
                self.scanning = false
                self.step = .choose
            }
        }
    }

    var selectedItems: [DevItem] { scan.allItems.filter { selected.contains($0.id) } }

    /// Creates the encrypted store on the chosen disk with the user's password, then starts.
    func finish() {
        guard let volume, EncryptedStore.passwordProblem(password, confirm: confirm) == nil else { return }
        preparing = true
        keyError = ""
        let scan = self.scan, selected = self.selected, password = self.password, option = schedule.option
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let setup = try EncryptedStore.createOrAdopt(on: volume, password: password)
                var config = DevEnvironment.config(from: scan, selected: selected, backupPath: setup.destination)
                config.encryption = EncryptionConfig(container: setup.container, volume: setup.volume,
                                                     share: NAS.share(at: volume)?.url ?? "")
                DispatchQueue.main.async {
                    self.preparing = false
                    self.password = ""; self.confirm = ""
                    self.onFinish?(config, option)
                }
            } catch {
                DispatchQueue.main.async { self.preparing = false; self.keyError = error.localizedDescription }
            }
        }
    }
}

struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            Group {
                switch model.step {
                case .welcome: welcome
                case .choose: choose
                case .disk: disk
                case .schedule: schedule
                case .summary: summary
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(24)
        }
        .frame(minWidth: 720, minHeight: 560)
        .onAppear { model.refreshDisks() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "externaldrive.badge.checkmark")
                .font(.system(size: 22, weight: .semibold)).foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(AppIdentity.name).font(.title2.weight(.bold))
                Text("Il tuo ambiente di sviluppo, al sicuro e pronto da rimettere su un Mac nuovo.")
                    .font(.callout).foregroundColor(.secondary)
            }
            Spacer()
            if model.step != .welcome {
                Text("Passo \(model.step.rawValue) di 4").font(.caption).foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 16)
    }

    // MARK: Steps

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Cosa vuoi fare?").font(.title3.weight(.semibold))
            choiceCard(symbol: "shield.lefthalf.filled", title: "Proteggere questo Mac",
                       text: "Trovo da solo progetti, configurazioni di terminale, editor, assistenti AI, linguaggi, database e programmi installati. Tu scegli cosa tenere.",
                       action: "Analizza questo Mac", busy: model.scanning) { model.startScan() }
            if let found = model.encryptedBackups.first {
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: "lock.laptopcomputer").font(.system(size: 26)).foregroundColor(.accentColor).frame(width: 36)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Questo è un Mac nuovo").font(.headline)
                        Text("Su \(found.disk) c'è un backup cifrato. Scrivi la sua password per aprirlo: poi lo rimetto una fase alla volta.")
                            .font(.callout).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            SecureField("Password del backup", text: $model.typedKey)
                                .textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced)).frame(maxWidth: 380)
                            Button("Apri il backup") { model.openEncrypted(found) }
                                .buttonStyle(.borderedProminent).disabled(model.typedKey.isEmpty)
                        }
                        if !model.keyError.isEmpty { Text(model.keyError).font(.caption).foregroundColor(.red) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(.controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(.separatorColor)))
            } else if let backup = model.existingBackups.first {
                choiceCard(symbol: "laptopcomputer.and.arrow.down", title: "Questo è un Mac nuovo",
                           text: "Ho trovato un backup su \(backup.volume) (\(backup.snapshots.count) copie). Lo rimetto una fase alla volta: progetti, configurazioni, database e programmi da reinstallare. Niente parte da solo senza il tuo consenso.",
                           action: "Rimetti questo Mac com'era", busy: false) { model.onRestoreNewMac?(backup.backupDir) }
            } else {
                Text("Mac nuovo? Collega il disco con il backup del vecchio Mac e potrai rimetterlo com'era da qui.")
                    .font(.callout).foregroundColor(.secondary)
                Button("Ho collegato il disco") { model.refreshDisks() }
            }
        }
    }

    private func choiceCard(symbol: String, title: String, text: String, action: String, busy: Bool,
                            perform: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.system(size: 26)).foregroundColor(.accentColor).frame(width: 36)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                Text(text).font(.callout).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button(action, action: perform).buttonStyle(.borderedProminent).disabled(busy)
                    if busy { ProgressView().controlSize(.small); Text("Analizzo…").font(.caption).foregroundColor(.secondary) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(.separatorColor)))
    }

    private var choose: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ecco cosa ho trovato. Ho già scelto quello che serve: togli quello che non vuoi.")
                .font(.callout)
            List {
                ForEach(model.scan.groups) { group in
                    Section {
                        ForEach(group.items) { item in itemRow(item, group: group) }
                    } header: {
                        groupHeader(group)
                    }
                }
                if !model.scan.toolchains.isEmpty {
                    Section {
                        ForEach(model.scan.toolchains, id: \.self) { t in
                            HStack {
                                Image(systemName: "checkmark.seal").foregroundColor(.green)
                                Text(t.name)
                                Spacer()
                                Text(t.detail).font(.caption).foregroundColor(.secondary)
                            }
                        }
                    } header: {
                        Label("Programmi e linguaggi installati", systemImage: "hammer")
                    } footer: {
                        Text("Non li copio: salvo l'elenco a ogni backup, e su un Mac nuovo ti propongo di reinstallarli uno per uno.")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            footer(back: .welcome, next: .disk, nextTitle: "Avanti (\(model.selected.count) scelti)")
        }
    }

    private func groupHeader(_ group: DevGroup) -> some View {
        let ids = group.items.filter { !$0.sensitive }.map(\.id)
        let all = !ids.isEmpty && ids.allSatisfy { model.selected.contains($0) }
        return HStack {
            Label(group.title, systemImage: group.symbol).font(.headline)
            Spacer()
            if group.id != "credenziali" && !ids.isEmpty {
                Button(all ? "Nessuno" : "Tutti") {
                    if all { ids.forEach { model.selected.remove($0) } } else { ids.forEach { model.selected.insert($0) } }
                }
                .buttonStyle(.link).font(.caption)
            }
        }
    }

    private func itemRow(_ item: DevItem, group: DevGroup) -> some View {
        Toggle(isOn: Binding(get: { model.selected.contains(item.id) },
                             set: { on in if on { model.selected.insert(item.id) } else { model.selected.remove(item.id) } })) {
            HStack(spacing: 6) {
                if item.sensitive { Image(systemName: "key.fill").foregroundColor(.orange).font(.caption) }
                Text(item.name)
                Spacer()
                Text(item.detail).font(.caption).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
        .help(item.sensitive ? "Contiene credenziali. Il disco di backup non è cifrato: sceglilo solo se il disco lo è." : item.paths.joined(separator: "\n"))
    }

    private var disk: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Dove salvo i backup?").font(.title3.weight(.semibold))
            if model.volumes.isEmpty {
                Text("Nessun disco esterno collegato. Collegane uno (meglio se cifrato) e premi Aggiorna.")
                    .foregroundColor(.orange)
            }
            ForEach(model.volumes, id: \.self) { vol in
                HStack {
                    Image(systemName: model.volume == vol ? "largecircle.fill.circle" : "circle").foregroundColor(.accentColor)
                    Image(systemName: NAS.share(at: vol) == nil ? "externaldrive" : "server.rack")
                    VStack(alignment: .leading) {
                        Text(vol.lastPathComponent).font(.body.weight(.medium))
                        Text(diskDetail(vol)).font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture { model.volume = vol }
            }
            Button("Aggiorna") { model.refreshDisks() }
            OnboardingNASSection(model: model, browser: model.nasBrowser)
            Spacer()
            footer(back: .choose, next: .schedule, nextTitle: "Avanti", nextEnabled: model.volume != nil)
        }
    }

    private func diskDetail(_ vol: URL) -> String {
        let values = try? vol.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
        let free = UInt64(values?.volumeAvailableCapacity ?? 0), total = UInt64(values?.volumeTotalCapacity ?? 0)
        let existing = FileManager.default.fileExists(atPath: vol.appendingPathComponent(AppIdentity.legacyName).path)
            ? " · contiene già dei backup" : ""
        return "\(Fmt.formatBytes(free)) liberi su \(Fmt.formatBytes(total))\(existing)"
    }

    private var schedule: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Quando faccio il backup?").font(.title3.weight(.semibold))
            Picker("", selection: $model.schedule) {
                ForEach(OnboardingModel.Schedule.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.radioGroup)
            Text("Se il disco non è collegato, lo salto e riprovo all'orario successivo. Ogni backup copia solo quello che è cambiato.")
                .font(.callout).foregroundColor(.secondary)
            Spacer()
            footer(back: .disk, next: .summary, nextTitle: "Avanti")
        }
    }

    private var summary: some View {
        let items = model.selectedItems
        let dbs = items.filter { $0.id.hasPrefix("postgres:") }.count
        let creds = items.filter(\.sensitive).count
        return VStack(alignment: .leading, spacing: 12) {
            Text("Tutto pronto").font(.title3.weight(.semibold))
            summaryRow("folder", "\(items.count - dbs) cose da salvare")
            if dbs > 0 { summaryRow("cylinder.split.1x2", dbs == 1 ? "1 database, copiato in modo coerente" : "\(dbs) database, copiati in modo coerente") }
            if creds > 0 { summaryRow("key.fill", "\(creds) credenziali scelte da te (il disco deve essere cifrato)") }
            summaryRow("externaldrive", "Disco: \(model.volume?.lastPathComponent ?? "-")")
            summaryRow("clock", "Frequenza: \(model.schedule.rawValue)")
            summaryRow("hammer", "Elenco dei programmi installati: salvato a ogni backup")
            summaryRow("lock.fill", "Backup cifrato dall'app (AES-256) con una password che scegli tu")
            SecureField("Password (almeno \(EncryptedStore.minimumPasswordLength) caratteri, anche una frase)", text: $model.password)
                .textFieldStyle(.roundedBorder).frame(maxWidth: 420)
            SecureField("Ripeti la password", text: $model.confirm).textFieldStyle(.roundedBorder).frame(maxWidth: 420)
            Text("Resta nel Portachiavi di questo Mac. Su un Mac nuovo te la chiedo: senza, i backup non si aprono.")
                .font(.caption).foregroundColor(.secondary)
            if let problem = EncryptedStore.passwordProblem(model.password, confirm: model.confirm), !model.password.isEmpty {
                Text(problem).font(.caption).foregroundColor(.orange)
            }
            if !model.keyError.isEmpty { Text(model.keyError).font(.caption).foregroundColor(.red) }
            Spacer()
            HStack {
                Button("Indietro") { model.step = .schedule }
                Spacer()
                if model.preparing { ProgressView().controlSize(.small); Text("Preparo…").font(.caption).foregroundColor(.secondary) }
                Button("Inizia il primo backup") { model.finish() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(model.preparing || model.volume == nil
                              || EncryptedStore.passwordProblem(model.password, confirm: model.confirm) != nil)
            }
        }
    }

    private func summaryRow(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol).font(.body)
    }

    private func footer(back: OnboardingModel.Step, next: OnboardingModel.Step, nextTitle: String,
                        nextEnabled: Bool = true) -> some View {
        HStack {
            Button("Indietro") { model.step = back }
            Spacer()
            Button(nextTitle) { model.step = next }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(!nextEnabled)
        }
    }
}

final class OnboardingWindowController: NSWindowController {
    init(model: OnboardingModel) {
        let hosting = NSHostingController(rootView: OnboardingView(model: model))
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.setContentSize(NSSize(width: 760, height: 620))
        window.center()
        window.isReleasedWhenClosed = false
        window.title = "Benvenuto in \(AppIdentity.name)"
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// "Oppure un NAS": the NAS found on the network and an address field. macOS's own window asks
/// for the NAS password and shows its shared folders; the chosen one joins the list above.
struct OnboardingNASSection: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject var browser: NASBrowser

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Oppure un NAS").font(.headline).padding(.top, 6)
            ForEach(browser.names, id: \.self) { name in
                HStack {
                    Image(systemName: "server.rack").foregroundColor(.secondary)
                    Text(name)
                    Spacer()
                    if model.nasConnecting == NASBrowser.host(forService: name) { ProgressView().controlSize(.small) }
                    Button("Collega…") { model.connectNAS(NASBrowser.host(forService: name)) }.disabled(model.nasConnecting != nil)
                }
            }
            HStack {
                TextField("Indirizzo del NAS (per esempio unas.local)", text: $model.nasAddress)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.connectNAS(model.nasAddress) }
                Button("Collega…") { model.connectNAS(model.nasAddress) }
                    .disabled(model.nasAddress.trimmingCharacters(in: .whitespaces).isEmpty || model.nasConnecting != nil)
            }
            Text("Scegli «Ricorda la password nel Portachiavi»: serve ai backup notturni.")
                .font(.caption).foregroundColor(.secondary)
            if !model.nasError.isEmpty { Text(model.nasError).font(.caption).foregroundColor(.orange) }
        }
        .onAppear { browser.start() }
    }
}
