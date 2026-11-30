import Cocoa
import SwiftUI

/// "Limite di spazio" (4.6): how much the backups may use, and how many days of history that
/// keeps at today's pace. The figures come from the snapshots' manifests and the disk itself.
final class SpaceLimitModel: ObservableObject {
    @Published private(set) var usage: SpaceBudget.Usage?
    @Published private(set) var estimate: SpaceBudget.Estimate?
    @Published private(set) var loading = true
    @Published var enabled: Bool
    @Published var limitGB: Double
    @Published var minDays: Int

    var onSave: ((UInt32, UInt32) -> Void)?
    /// The limit needs an encrypted backup: its volume holds the backups alone.
    let available: Bool
    private var previewing = false

    init(config: Config) {
        available = SpaceBudget.appliesTo(config)
        enabled = config.retention.maxGB > 0
        limitGB = Double(config.retention.maxGB)
        minDays = Int(config.retention.minDays)
        let destination = URL(fileURLWithPath: config.destination.path)
        let disk = config.diskURL
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let usage = SpaceBudget.usage(at: destination, disk: disk)
            let estimate = SpaceBudget.estimate(destination: destination)
            DispatchQueue.main.async { [weak self, usage, estimate] in
                guard let self, !self.previewing else { return }
                self.usage = usage
                self.estimate = estimate
                self.loading = false
                if self.limitGB <= 0, let usage {
                    // A first proposal: 80% of the disk.
                    self.limitGB = (Double(usage.capacity) * 0.8 / Double(SpaceBudget.gigabyte)).rounded()
                }
            }
        }
    }

    var capacityGB: Double { Double(usage?.capacity ?? 0) / Double(SpaceBudget.gigabyte) }
    var usedGB: Double { Double(usage?.used ?? 0) / Double(SpaceBudget.gigabyte) }
    var limitBytes: UInt64 { UInt64(max(0, limitGB)) * SpaceBudget.gigabyte }
    /// The smallest sensible limit: one full copy plus the days always kept.
    var minimumGB: Double {
        guard let estimate else { return 1 }
        return (Double(estimate.limit(keeping: minDays)) / Double(SpaceBudget.gigabyte)).rounded(.up)
    }

    var daysText: String {
        guard let estimate else { return "" }
        guard let days = estimate.days(fitting: limitBytes) else {
            return "Non so ancora quanto crescono i backup: serve qualche giorno di storia."
        }
        if days < minDays {
            return "Troppo poco: una copia completa occupa circa \(Fmt.formatBytes(estimate.baseline)) e tieni sempre \(minDays) giorni. Servono almeno \(Int(minimumGB)) GB."
        }
        return "Ci stanno circa \(Self.daysLabel(days)) di backup, al ritmo di oggi."
    }

    static func daysLabel(_ days: Int) -> String {
        if days >= 730 { return "\(days / 365) anni" }
        if days >= 60 { return "\(days / 30) mesi" }
        return days == 1 ? "1 giorno" : "\(days) giorni"
    }

    /// For `render-destination` only: sample figures, nothing measured or saved.
    func preview(usage: SpaceBudget.Usage, estimate: SpaceBudget.Estimate, limitGB: Double) {
        previewing = true
        self.usage = usage; self.estimate = estimate; self.loading = false
        self.enabled = true; self.limitGB = limitGB
    }

    func save() {
        let gb = enabled ? UInt32(max(1, min(limitGB.rounded(), Double(UInt32.max)))) : 0
        onSave?(gb, UInt32(max(1, minDays)))
    }
}

struct SpaceLimitView: View {
    @ObservedObject var model: SpaceLimitModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "internaldrive.fill").font(.system(size: 26)).foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Limite di spazio").font(.title2.weight(.bold))
                    Text("Come un registratore di videosorveglianza: oltre il limite elimino i backup più vecchi.")
                        .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            if !model.available {
                Label("Il limite funziona con i backup cifrati: lì lo spazio è solo dei backup. Cifra i backup dal menu, poi torna qui.",
                      systemImage: "lock.open").foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
                Spacer()
            } else if model.loading {
                HStack { ProgressView().controlSize(.small); Text("Misuro lo spazio dei backup…") }
                Spacer()
            } else if let usage = model.usage, let estimate = model.estimate {
                facts(usage, estimate)
                Toggle("Limita lo spazio dei backup", isOn: $model.enabled)
                if model.enabled { controls }
                Spacer()
                HStack {
                    Spacer()
                    Button("Salva") { model.save() }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(model.enabled && model.limitGB < 1)
                }
            } else {
                Label("Collega il disco di backup per misurare lo spazio.", systemImage: "externaldrive.badge.xmark")
                    .foregroundColor(.orange)
                Spacer()
            }
        }
        .padding(24)
        .frame(width: 560, height: 470)
    }

    private func facts(_ usage: SpaceBudget.Usage, _ estimate: SpaceBudget.Estimate) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            row("Usati ora", "\(Fmt.formatBytes(usage.used)) di \(Fmt.formatBytes(usage.capacity))")
            row("Una copia completa", "circa \(Fmt.formatBytes(estimate.baseline))")
            row("Crescita al giorno", estimate.dailyGrowth > 0 ? "circa \(Fmt.formatBytes(estimate.dailyGrowth))" : "non ancora nota")
            row("Storia tenuta oggi", SpaceLimitModel.daysLabel(estimate.historyDays))
        }
        .font(.callout)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Slider(value: $model.limitGB, in: max(1, min(model.minimumGB, model.capacityGB))...max(2, model.capacityGB))
                TextField("GB", value: $model.limitGB, format: .number.precision(.fractionLength(0)))
                    .textFieldStyle(.roundedBorder).frame(width: 80).multilineTextAlignment(.trailing)
                Text("GB")
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Spazio massimo per i backup, in GB")
            Text(model.daysText).fixedSize(horizontal: false, vertical: true)
                .foregroundColor(model.limitGB < model.minimumGB ? .orange : .primary)
            Stepper("Tieni sempre almeno \(model.minDays) giorni", value: $model.minDays, in: 1...90)
            Text("Gli ultimi 3 backup completi e gli ultimi \(model.minDays) giorni non vengono mai eliminati, anche oltre il limite: in quel caso ti avviso. La pulizia parte dopo un backup, in sottofondo, e si vede nel menu.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack { Text(title).foregroundColor(.secondary); Spacer(); Text(value).monospacedDigit() }
    }
}

final class SpaceLimitWindowController: NSWindowController {
    init(model: SpaceLimitModel) {
        let window = NSWindow(contentViewController: NSHostingController(rootView: SpaceLimitView(model: model)))
        window.styleMask = [.titled, .closable]
        window.title = "Limite di spazio"
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
