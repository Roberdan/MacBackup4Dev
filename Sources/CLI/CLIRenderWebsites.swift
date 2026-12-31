import AppKit
import SwiftUI

/// Debug-only: `MacBackup4Dev render-websites <out-dir>` draws "Siti web" in its main states, reading invented
/// sites from a temporary home. Nothing of the user is read, no copy starts, launchd is not asked.
extension CLIHandler {
    @MainActor
    static func renderWebsites(to dir: String) throws {
        _ = NSApplication.shared
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("mb4d-websites-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        var environment = WebsitesModel.Environment()
        environment.home = home.path
        environment.config = home.appendingPathComponent("config.toml")
        environment.agent = WebsiteAgent(home: home.path)
        environment.agent.launchctl = { _ in (0, "", "") }
        environment.launch = { _, _ in throw err("solo un'anteprima") }
        environment.preview = { _, _, _ in throw err("solo un'anteprima") }
        environment.stop = { _ in }
        environment.background = { $0() }
        environment.main = { $0() }

        var held: [Int32] = []
        defer { held.forEach { close($0) } }
        func archive(_ url: String) throws -> WebsiteArchive {
            try WebsiteArchive(siteID: WebsiteConfig(name: "x", url: url).site().siteID, root: WebsiteArchive.root(home: home.path))
        }
        func write<T: Encodable>(_ value: T, _ folder: URL, _ name: String) throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try WebsiteJSON.encode(value).write(to: folder.appendingPathComponent(name))
        }
        func save(_ url: String, daysAgo: Double, pages: Int, files: Int, warnings: [String] = [], failures: Int = 0) throws {
            let site = try archive(url), date = Date().addingTimeInterval(-daysAgo * 86_400)
            try write(WebsiteManifest(
                siteID: site.siteID, siteURL: url, generation: "demo", startedAt: date, finishedAt: date, adapter: "generic", toolVersion: "0",
                complete: true, pages: pages, removedPages: 0, assets: files, files: ["index.json": .init(sha256: "0", size: Int64(files) * 240_000)],
                wholeCrawlAt: date, warnings: warnings.isEmpty ? nil : warnings,
                failures: failures == 0 ? nil : (1...failures).map { .init(url: "\(url)/old-\($0)", reason: "404") }), site.current, WebsiteLayout.manifest)
        }
        func crawl(_ url: String, _ change: (inout WebsiteProgress) -> Void) throws {
            let site = try archive(url)
            var progress = WebsiteProgress(siteID: site.siteID, siteURL: url, startedAt: Date())
            progress.crawl.isSeeded = true
            change(&progress)
            try write(progress, site.staging, WebsiteLayout.progress)
        }

        let names = ["www": "https://www.example.com", "blog": "https://blog.example.org", "shop": "https://shop.example.com",
                     "docs": "https://docs.example.org"]
        func configure(_ sites: [String]) throws {
            var config = menuDemoConfig
            config.websites = sites.map { .init(name: $0, url: names[$0]!) }
            config.source.paths += try sites.map { try archive(names[$0]!).current.path }
            try config.save(to: environment.config)
        }
        func draw(_ name: String, _ prepare: (WebsitesModel) -> Void = { _ in }) throws {
            let model = WebsitesModel(environment: environment)
            model.refresh(askingLaunchd: true)
            prepare(model)
            let host = NSHostingView(rootView: WebsitesView(model: model).background(Color(nsColor: .windowBackgroundColor)))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            if let look = ProcessInfo.processInfo.environment["MB4D_APPEARANCE"] {
                host.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
            }
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw err("render failed for \(name)") }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else { throw err("png failed for \(name)") }
            let out = (dir as NSString).appendingPathComponent("siti-\(name).png")
            try png.write(to: URL(fileURLWithPath: out))
            print("\(out)  \(Int(host.bounds.width))×\(Int(host.bounds.height)) pt")
        }

        try configure([])
        try draw("nessuno")
        try draw("aggiungi") { $0.draft = .init(url: "www.example.com") }

        try configure(["www"])
        try draw("mai-copiato")
        try environment.agent.install(.weekly)
        try save(names["www"]!, daysAgo: 2, pages: 1_412, files: 4_530, warnings: ["2 pagine con JSON illeggibile"], failures: 14)
        try draw("uno")
        let kit = home.appendingPathComponent("kit")
        try write(["title": "Example", "smtpPassword": "demo-1234"], kit, "site-settings.json")
        try write(["date": "2020-01-31"], kit, "manifest.json")
        _ = try WebsitePanelKit.importKit(at: kit, into: archive(names["www"]!), isEncrypted: true, confirmed: false, backupIsRunning: { false })
        try draw("pannello")
        try draw("rimuovi") { $0.askToRemove("www") }
        try draw("esporta") { $0.export = .init(site: "www", part: .section, path: "/blog") }
        environment.launch = { _, ended in ended(0, ""); return 1 }
        environment.chooseFolder = { URL(fileURLWithPath: "/tmp") }
        environment.reveal = { _ in }
        environment.browse = { _ in }
        environment.preview = { _, opened, _ in opened(URL(string: "http://127.0.0.1:50000/")!); return 1 }
        try draw("esportato") {
            $0.export = .init(site: "www")
            $0.startExport()
            $0.openPreview("www")
        }
        environment.launch = { _, _ in throw err("solo un'anteprima") }

        try configure(["www", "blog", "shop", "docs"])
        try crawl(names["blog"]!) {
            $0.done = Set((0..<318).map(String.init))
            $0.queue = (0..<1_094).map { "https://blog.example.org/\($0)" }
        }
        held.append(try archive(names["blog"]!).lock())
        try save(names["shop"]!, daysAgo: 9, pages: 96, files: 310)
        try crawl(names["shop"]!) { $0.refusedDrop = .init(previous: 96, found: 71) }
        try crawl(names["docs"]!) { $0.done = ["a", "b"]; $0.queue = ["https://docs.example.org/3"] }
        try archive(names["docs"]!).setPausedByUser(true)
        try draw("piu-siti")
        try configure(["shop", "docs"])
        try draw("da-guardare")
    }
}
