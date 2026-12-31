import SwiftUI
import AppKit

/// Debug-only: `MacBackup4Dev render-menu <out-dir>` draws the menu popover in its main
/// states to PNG files, so its layout can be checked without clicking the menu bar.
extension CLIHandler {
    static var menuDemoConfig: Config {
        Config(source: SourceConfig(paths: ["~/Projects"]),
               destination: DestinationConfig(path: "/Volumes/Backup demo/MacBackup4Dev"),
               exclude: ExcludeConfig(patterns: []), retention: RetentionConfig())
    }

    @MainActor
    static func renderMenu(to dir: String) throws {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let now = Date()
        func summary(_ level: ProtectionSummary.Level, _ headline: String, _ detail: String,
                     incomplete: Bool = false) -> ProtectionSummary {
            ProtectionSummary(level: level, headline: headline, detail: detail, lastComplete: "x",
                              lastCompleteDate: now.addingTimeInterval(-7200), latestIsIncomplete: incomplete,
                              latestReasons: incomplete ? ["5 file non copiati per errore."] : [],
                              looksLikeNewMac: false,
                              days: [.none, .none, .none, .complete, .complete, .none, .complete, .none,
                                     .complete, .none, .complete, .incomplete, .complete, .complete],
                              reposWithSavedCommits: 6, databasesSaved: 3, filesInLastComplete: 171_604)
        }
        // MB4D_DEMO=1: sample data only (README screenshots never show a real disk or folder).
        let demo = ProcessInfo.processInfo.environment["MB4D_DEMO"] != nil
        let cfg = demo ? Self.menuDemoConfig : try? Config.load(from: Config.defaultPath)
        let states: [(String, (AppUIState) -> Void)] = [
            ("protetto", { s in
                s.appState = .idle
                s.protection = summary(.protected, "Protetto · ultimo completo 2 ore fa", "oggi 07:42 · 0 errori")
            }),
            ("fresco-giallo", { s in
                s.appState = .idle
                s.protection = summary(.attention, "Ultimo completo 30 ore fa", "ieri 03:12 · 0 errori")
                s.protection?.lastCompleteDate = now.addingTimeInterval(-30 * 3600)
            }),
            ("fresco-rosso", { s in
                s.appState = .idle
                s.protection = summary(.attention, "Ultimo completo 3 giorni fa", "27 nov 23:40 · 0 errori")
                s.protection?.lastCompleteDate = now.addingTimeInterval(-73 * 3600)
            }),
            ("pulizia", { s in
                s.appState = .idle
                s.protection = summary(.protected, "Protetto · ultimo completo 2 ore fa", "oggi 07:42 · 0 errori")
                var job = CleanupJob.State(destination: "/Volumes/Backup demo/MacBackup4Dev", cutoff: now, pending: Array(repeating: "x", count: 20),
                                           totalFiles: 31 * 2_500_000, startedAt: now, freeAtStart: 0)
                job.done = Array(repeating: "y", count: 10); job.current = "z"
                job.removedFiles = 26_000_000; job.activeSeconds = 3 * 3600
                s.cleanupJob = job; s.cleanupJobRunning = true; s.cleanupFreedBytes = 61 * 1_073_741_824
            }),
            ("pulizia-pausa", { s in
                s.appState = .idle
                s.protection = summary(.protected, "Protetto · ultimo completo 2 ore fa", "oggi 07:42 · 0 errori")
                var job = CleanupJob.State(destination: "/Volumes/Backup demo/MacBackup4Dev", cutoff: now, pending: Array(repeating: "x", count: 20),
                                           totalFiles: 31 * 2_500_000, startedAt: now, freeAtStart: 0)
                job.done = Array(repeating: "y", count: 11); job.removedFiles = 27_500_000; job.activeSeconds = 3 * 3600
                s.cleanupJob = job; s.cleanupJobRunning = false; s.cleanupJobWaiting = "riprende quando colleghi il disco"
                s.cleanupFreedBytes = 64 * 1_073_741_824
            }),
            ("in-corso", { s in
                s.appState = .running
                s.protection = summary(.protected, "Protetto · ultimo completo 2 ore fa", "6 ott 22:24 · 171604 file · 0 errori")
                var st = BackupStatusFile()
                st.state = "running"; st.filesDone = 144_500; st.filesTotal = 171_000
                st.phase = "copying"; st.scanFinished = true
                st.bytesPerSec = 7_300; st.etaSecs = 85
                st.currentFile = demo ? "GitHub/my-app/src/components/Header.tsx" : "GitHub/MirrorHR_Set/research-cloud-api/data/A13A-CB806E0D8DF4.json"
                s.status = st
            }),
            ("scansione", { s in
                s.appState = .running
                s.protection = summary(.protected, "Protetto", "Ultimo backup completo")
                var st = BackupStatusFile(state: "running", phase: "scanning", filesTotal: 156_000,
                                          filesDone: 151_000, etaSecs: 42)
                st.scanFinished = false
                st.currentFile = "GitHub/my-app/src/main.swift"
                s.status = st
            }),
            ("verifica", { s in
                s.appState = .running
                s.protection = summary(.protected, "Protetto", "Ultimo backup completo")
                var st = BackupStatusFile(state: "running", phase: "finalizing", filesTotal: 171_000,
                                          filesDone: 171_000, etaSecs: 42)
                st.scanFinished = true
                st.currentFile = "Salvo i commit non pubblicati e i database…"
                s.status = st
            }),
            ("avvisi", { s in
                s.appState = .idle
                s.protection = summary(.attention, "Attenzione · ultimo completo ieri", "L'ultimo backup è incompleto: 5 file non copiati", incomplete: true)
                s.coverageGaps = [CoverageGap(kind: .folder, path: "~/Projects/new-app",
                                              lastModified: ISO8601DateFormatter().string(from: now), approximateBytes: 1_000_000)]
            }),
            ("siti", { s in
                s.appState = .idle
                s.protection = summary(.protected, "Protetto · ultimo completo 2 ore fa", "oggi 07:42 · 0 errori")
                s.websitesLine = "Siti web: «blog» richiede attenzione"
            }),
            ("aggiunte", { s in
                s.appState = .idle
                s.protection = summary(.protected, "Protetto · ultimo completo 2 ore fa", "oggi 07:42 · 0 errori")
                var st = BackupStatusFile()
                st.state = "idle"; st.lastResult = "complete"
                st.autoIncluded = ["~/Projects/new-app", "~/.config/nvim"]
                s.status = st
                s.pendingAutomatic = ["~/Projects/draft-api", "~/Projects/notes", "~/.config/helix", "~/Projects/site"].map {
                    CoverageGap(kind: .folder, path: $0, lastModified: ISO8601DateFormatter().string(from: now), approximateBytes: 0)
                }
            }),
            ("chiusura-disco", { s in
                s.appState = .idle
                s.ejection = EjectionFeedback(disk: Self.menuDemoConfig.diskURL, phase: .closingStore)
            }),
            ("espulsione-disco", { s in
                s.appState = .idle
                s.ejection = EjectionFeedback(disk: Self.menuDemoConfig.diskURL, phase: .ejecting)
            }),
            ("disco-espulso", { s in
                s.appState = .diskAbsent
                s.ejection = EjectionFeedback(disk: Self.menuDemoConfig.diskURL, phase: .succeeded)
            }),
            ("espulsione-fallita", { s in
                s.appState = .idle
                s.ejection = EjectionFeedback(disk: Self.menuDemoConfig.diskURL,
                                              phase: .failed("Backup demo è in uso da: Finder, Terminal. Chiudili e riprova."))
            }),
        ]
        for (name, apply) in states {
            let state = AppUIState()
            state.config = cfg
            state.cachedHasBackups = true
            state.cachedBackupAccessible = name != "disco-espulso"
            state.cachedCanUndo = true
            state.scheduleLabel = "ogni 1h"
            state.onRequestScheduleMenu = {}
            state.onRequestLoginItem = {}
            apply(state)
            let view = PopoverView().environmentObject(state)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else {
                throw err("render failed for \(name)")
            }
            let out = (dir as NSString).appendingPathComponent("menu-\(name).png")
            try png.write(to: URL(fileURLWithPath: out))
            print("\(out)  \(Int(image.size.width))×\(Int(image.size.height)) pt")
        }
    }

    /// `MacBackup4Dev render-destination <out-dir>`: the "Disco di backup" window in its steps,
    /// drawn with real AppKit controls (an offscreen window), sample places only.
    @MainActor
    static func renderDestination(to dir: String) throws {
        _ = NSApplication.shared
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let disk = DestinationModel.Place(folder: URL(fileURLWithPath: "/Volumes/Archivio"), share: nil)
        let nas = DestinationModel.Place(folder: URL(fileURLWithPath: "/Volumes/MacBackup"),
                                         share: NetworkShare(host: "UNAS-Pro._smb._tcp.local", share: "MacBackup", user: "roberto"))
        let empty = DestinationMove.Inspection(existingVolume: nil, partialCopy: false, historyBytes: 1_030 * 1_073_741_824,
                                               freeBytes: 7_800 * 1_073_741_824, choices: [.copyHistory, .startFresh])
        let steps: [(String, DestinationModel.Step, DestinationModel.Place?)] = [
            ("scegli", .choose, nil),
            ("conferma", .confirm, nas),
            ("copia", .working("Copio tutti i backup su MacBackup su UNAS-Pro…"), nas),
            ("fatto", .done("Da ora i backup vanno su MacBackup su UNAS-Pro, con tutto lo storico. Il disco di prima resta com'era."), nas),
            ("errore", .failed("NAS non raggiungibile (UNAS-Pro): riprovo quando torni sulla rete di casa"), nas),
        ]
        do {
            let gb = SpaceBudget.gigabyte
            let model = SpaceLimitModel(config: Self.menuDemoConfig)
            model.preview(usage: .init(used: 880 * gb, capacity: 1_863 * gb),
                          estimate: .init(baseline: 423 * gb, dailyGrowth: 14 * gb, historyDays: 22), limitGB: 1_490)
            let host = NSHostingView(rootView: SpaceLimitView(model: model).background(Color(nsColor: .windowBackgroundColor)))
            host.frame = NSRect(x: 0, y: 0, width: 560, height: 470)
            if let look = ProcessInfo.processInfo.environment["MB4D_APPEARANCE"] {
                host.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
            }
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                let out = (dir as NSString).appendingPathComponent("limite-spazio.png")
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                print(out)
            }
        }
        for (name, step, place) in steps {
            let model = DestinationModel(currentConfig: { Self.menuDemoConfig })
            model.browser.stop()
            model.preview(step, place: place, inspection: place == nil ? nil : empty, disks: [disk], shares: [nas])
            let host = NSHostingView(rootView: DestinationView(model: model)
                .background(Color(nsColor: .windowBackgroundColor)))
            host.frame = NSRect(x: 0, y: 0, width: 600, height: 560)
            if let look = ProcessInfo.processInfo.environment["MB4D_APPEARANCE"] {
                host.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
            }
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw err("render failed for \(name)") }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else { throw err("png failed for \(name)") }
            let out = (dir as NSString).appendingPathComponent("disco-\(name).png")
            try png.write(to: URL(fileURLWithPath: out))
            print(out)
        }
    }
}
