import Cocoa
import SwiftUI

struct WebsitesView: View {
    @ObservedObject var model: WebsitesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            if let message = model.message {
                Label(message, systemImage: "exclamationmark.circle").foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.isAutomaticOff {
                HStack {
                    Label("La copia automatica non è attiva su questo Mac.", systemImage: "clock.badge.exclamationmark")
                    Spacer()
                    Button("Attiva") { model.turnAutomaticOn() }.disabled(model.isChanging)
                }
                .font(.callout)
            }
            if model.isLoaded && model.sites.isEmpty { empty } else { list }
            Divider()
            if model.draft != nil { form } else { footer }
        }
        .padding(20)
        .frame(width: 620, height: 640)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "globe").font(.system(size: 26)).foregroundColor(.accentColor).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Siti web").font(.title2.weight(.bold))
                Text("Copio solo ciò che un visitatore può vedere: impostazioni del pannello, bozze, pagine protette e risposte ai moduli restano fuori.")
                    .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Spacer()
            Text("Nessun sito").font(.headline)
            Text("Aggiungi l'indirizzo di un sito pubblico per tenerne una copia completa sul Mac e nei backup.")
                .foregroundColor(.secondary).multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(model.sites) { WebsiteRow(site: $0, model: model) }
            }
            .padding(.vertical, 2)
        }
    }

    private var footer: some View {
        HStack {
            Text("Le copie automatiche partono alle 3:00, solo con l'alimentatore collegato.")
                .font(.caption).foregroundColor(.secondary)
            Spacer()
            Button { model.draft = .init(); model.message = nil } label: { Label("Aggiungi sito…", systemImage: "plus") }
        }
    }

    private var form: some View {
        let draft = Binding(get: { model.draft ?? .init() }, set: { if model.draft != nil { model.draft = $0 } })
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Indirizzo, per esempio www.example.com", text: draft.url).onSubmit { model.add() }
                    .accessibilityLabel("Indirizzo del sito")
                TextField("Nome (facoltativo)", text: draft.name).frame(width: 150).onSubmit { model.add() }
                    .accessibilityLabel("Nome del sito, facoltativo")
            }
            .textFieldStyle(.roundedBorder)
            HStack {
                SchedulePicker(schedule: draft.schedule)
                Spacer()
                Button("Annulla") { model.draft = nil; model.message = nil }.keyboardShortcut(.cancelAction)
                Button("Aggiungi") { model.add() }.keyboardShortcut(.defaultAction)
                    .disabled(model.isChanging || draft.wrappedValue.url.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Text("Ora non contatto il sito: la prima copia parte con «Esegui ora» o all'orario automatico.")
                .font(.caption).foregroundColor(.secondary)
        }
    }
}

private struct SchedulePicker: View {
    @Binding var schedule: WebsiteSchedule

    var body: some View {
        Picker("Copia automatica", selection: $schedule) {
            Text("Settimanale").tag(WebsiteSchedule.weekly)
            Text("Giornaliera").tag(WebsiteSchedule.daily)
            // Only from the settings file: shown, not offered.
            if schedule == .monthly { Text("Mensile").tag(WebsiteSchedule.monthly) }
            Text("Spenta").tag(WebsiteSchedule.manual)
        }
        .pickerStyle(.menu).fixedSize()
    }
}

private struct WebsiteRow: View {
    let site: WebsiteOverview
    @ObservedObject var model: WebsitesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(site.name).font(.headline)
                    Text(site.address).font(.callout).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                }
                Spacer()
                if site.problem == nil {
                    SchedulePicker(schedule: Binding(get: { site.schedule }, set: { model.setSchedule($0, for: site.name) }))
                        .disabled(model.isChanging)
                }
            }
            if let problem = site.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                publicContent
                panelSettings
            }
            if model.removing == site.name { removal } else { actions }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color(nsColor: .separatorColor), lineWidth: 1))
    }

    private func state<Content: View>(_ title: String, _ symbol: String, _ tint: Color, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundColor(tint).frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.semibold))
                content().font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var publicContent: some View {
        let isSaved = site.copy?.isComplete == true
        return state("Contenuti pubblici", isSaved ? "checkmark.circle.fill" : "circle.dashed", isSaved ? .mlVerde : .secondary) {
            VStack(alignment: .leading, spacing: 3) {
                Text(site.copyText)
                if let counts = site.countsText { Text(counts).foregroundColor(.secondary).monospacedDigit() }
                if let text = site.protectionText {
                    Text(text).foregroundColor(site.protection == .missing || site.protection == .excluded ? .orange : .secondary)
                }
                if let text = site.warningsText, let copy = site.copy {
                    DisclosureGroup(text) {
                        let lines = copy.warnings + copy.failures
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(lines.prefix(10).enumerated()), id: \.offset) { Text($1).lineLimit(2).textSelection(.enabled) }
                            if lines.count > 10 { Text("… e altri \(lines.count - 10)") }
                        }
                        .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .foregroundColor(.secondary)
                }
                if let text = site.activityText {
                    HStack(spacing: 6) {
                        if site.isRunning { ProgressView().controlSize(.small).accessibilityHidden(true) }
                        Text(text).foregroundColor(site.isRunning || isSuspended ? .primary : .orange).monospacedDigit()
                    }
                }
                if let error = site.lastError { Text(error).foregroundColor(.red).textSelection(.enabled) }
            }
        }
    }

    private var panelSettings: some View {
        state("Impostazioni del pannello", "slider.horizontal.3", .secondary) {
            VStack(alignment: .leading, spacing: 3) {
                Text(site.panelText).foregroundColor(site.isPanelDamaged ? .orange : site.panel == nil ? .secondary : .primary)
                if let panel = site.panel {
                    let now = Date()
                    if site.isBackupPlain { Text("Il backup del Mac non è cifrato: chi ha il disco può leggerle").foregroundColor(.orange) }
                    DisclosureGroup(panel.needsLook(now: now) ? "Sezioni: alcune da completare o aggiornare" : "Sezioni") {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(panel.sections, id: \.section) { section in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(section.section.title)
                                    Spacer()
                                    Text(WebsitePanel.describe(section, now: now))
                                        .foregroundColor(section.status == .captured && !section.isOld(now: now) ? .secondary : .orange)
                                }
                                .help(section.notes.joined(separator: "; "))
                                .accessibilityElement(children: .combine)
                            }
                            if panel.toReenter > 0 {
                                Text("Password e chiavi non sono state copiate: l'elenco è in \(WebsitePanel.reenter), nella cartella «panel» della copia.")
                            }
                        }
                        .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .foregroundColor(.secondary)
                }
            }
        }
    }

    private var isSuspended: Bool {
        if case .paused(_, _, _, byUser: true) = site.activity { return true }
        return false
    }

    private var isDropRefused: Bool {
        if case .dropRefused = site.activity { return !site.isRunning }
        return false
    }

    private var actions: some View {
        HStack {
            if site.problem == nil {
                if site.isRunning {
                    Button("Sospendi") { model.suspend(site) }
                        .help("Si ferma dopo la richiesta in corso e tiene quello che ha già copiato.")
                } else {
                    Button(site.canResume ? "Riprendi" : "Esegui ora") { model.copy(site) }
                }
                if isDropRefused {
                    Button("Accetta…") { model.acceptingDrop = site.name }
                        .help("Se il sito si è davvero ridotto, la copia nuova prende il posto della vecchia.")
                        .confirmationDialog("Il sito si è davvero ridotto?", isPresented: Binding(
                            get: { model.acceptingDrop == site.name }, set: { if !$0 { model.acceptingDrop = nil } })) {
                            Button("Accetta la copia più piccola") { model.acceptDrop(site.name) }
                            Button("Annulla", role: .cancel) {}
                        } message: { Text("Le pagine che mancano restano nella copia, segnate come rimosse dal sito.") }
                }
                Button("Esporta per ricostruire") {}.disabled(true)
                Text("disponibile a breve").font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            Button("Rimuovi…") { model.askToRemove(site.name) }.disabled(site.isRunning || model.isChanging)
                .help(site.isRunning ? "Sospendi la copia prima di rimuovere il sito." : "Toglie il sito dall'elenco; la copia resta.")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Azioni per \(site.name)")
    }

    /// Also a copy left halfway takes space.
    private var hasFiles: Bool { site.copy != nil || site.panel != nil || site.activity != .none }

    private var removal: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text("Tolgo «\(site.name)» dall'elenco e non lo copio più. "
                 + (!hasFiles ? "" : model.deletesCopy ? "La copia sul Mac viene eliminata\(site.panel == nil ? "" : ", impostazioni del pannello comprese"); quelle già nei backup restano." : "La copia resta sul Mac."))
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                if hasFiles { Toggle("Elimina anche la copia sul Mac", isOn: $model.deletesCopy) }
                Spacer()
                Button("Annulla") { model.askToRemove(nil) }
                Button(model.deletesCopy ? "Elimina sito e copia" : "Rimuovi", role: model.deletesCopy ? .destructive : nil) { model.remove() }
                    .disabled(model.isChanging)
            }
        }
    }
}

final class WebsitesWindowController: NSWindowController, NSWindowDelegate {
    private let model: WebsitesModel
    private var timer: Timer?

    init(model: WebsitesModel) {
        self.model = model
        let window = NSWindow(contentViewController: NSHostingController(rootView: WebsitesView(model: model)))
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.title = "Siti web"
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func present() {
        model.refresh(askingLaunchd: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        guard timer == nil else { return }
        // Only while the window can be seen; the files are read again only when they changed.
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.window?.occlusionState.contains(.visible) == true else { return }
                self.model.refresh()
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        model.askToRemove(nil)
        model.draft = nil
        model.message = nil
    }
}
