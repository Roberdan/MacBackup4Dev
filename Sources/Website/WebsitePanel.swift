import Darwin
import Foundation

/// The parts of the control panel a kit may hold, with the name each has in the kit.
enum WebsitePanelSection: String, Codable, CaseIterable {
    case siteSettings = "site-settings", design, codeInjection = "code-injection", pages, forms, redirects, domains, integrations, exports

    var title: String {
        switch self {
        case .siteSettings: return "Impostazioni del sito"
        case .design: return "Design e CSS"
        case .codeInjection: return "Codice aggiunto"
        case .pages: return "Impostazioni delle pagine"
        case .forms: return "Moduli"
        case .redirects: return "Rinvii"
        case .domains: return "Domini e DNS"
        case .integrations: return "Servizi collegati"
        case .exports: return "Esportazioni ufficiali"
        }
    }

    /// The file it is made of; nil for a folder.
    var file: String? {
        switch self {
        case .siteSettings, .forms, .domains, .integrations: return rawValue + ".json"
        case .redirects: return rawValue + ".txt"
        case .design, .codeInjection, .pages, .exports: return nil
        }
    }

    private static let pictures: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]
    /// Anything else may hide what cannot be checked (an archive, a document) or be a program.
    var extensions: Set<String> {
        switch self {
        case .design: return Self.pictures.union(["css", "less", "scss", "json", "txt", "md", "svg", "woff", "woff2", "ttf", "otf"])
        case .codeInjection: return ["html", "htm", "js", "css", "json", "txt", "md"]
        case .pages: return Self.pictures.union(["json", "txt", "md", "html", "htm", "css", "js"])
        case .exports: return ["xml", "json", "csv", "tsv", "txt"]
        case .redirects: return ["txt"]
        case .siteSettings, .forms, .domains, .integrations: return ["json"]
        }
    }
}

/// `panel/manifest.json`: the settings of the control panel imported by hand. The kit says what was
/// captured; nobody can check it against the site, so these settings are never called complete.
struct WebsitePanel: Codable, Equatable {
    enum Status: String, Codable { case captured, partial, missing }

    struct Section: Codable, Equatable {
        var section: WebsitePanelSection
        var status: Status
        /// From the kit, otherwise from its files.
        var date: Date?
        var notes: [String]
        func isOld(now: Date) -> Bool { date.map { now.timeIntervalSince($0) > WebsitePanel.oldAfter } ?? false }
    }
    /// `original`: its name in the kit. `path`: where it is here.
    struct File: Codable, Equatable { var path: String; var original: String }
    struct Redaction: Codable, Equatable { var file: String; var field: String; var kind: WebsiteSecrets.Kind }
    struct Refusal: Codable, Equatable { var file: String; var reason: String }

    static let reenter = "REENTER.md"
    static let oldAfter: TimeInterval = 90 * 86_400

    var version = 1
    var importedAt: Date
    var sections: [Section]
    var kit: [File]
    /// Every file in `panel/` except this one, as in the manifest of the copy.
    var files: [String: WebsiteManifest.File]
    var redactions: [Redaction]
    var refused: [Refusal]
    /// In the kit, but not part of its layout: not copied.
    var unknown: [String]
    /// Nobody read what the pictures show.
    var pictures: Int

    // MARK: - Words

    /// A visitor's address taken out of an export is not something to type again.
    var toReenter: Int { redactions.filter { $0.kind != .personal }.count }

    var summary: String {
        let imported = sections.filter { $0.status != .missing }.count
        return "importate il \(Self.day(importedAt)), \(imported) \(imported == 1 ? "sezione" : "sezioni") su \(WebsitePanelSection.allCases.count), \(toReenter) da reinserire"
    }

    static func describe(_ section: Section, now: Date) -> String {
        let state: String
        switch section.status {
        case .missing: return "mancante"
        case .captured: state = "raccolta"
        case .partial: state = "parziale"
        }
        let date: String = section.date.map { " il \(day($0))" } ?? ""
        let age: String = section.isOld(now: now) ? ", più vecchia di 90 giorni" : ""
        return "\(state)\(date)\(age)"
    }

    func needsLook(now: Date) -> Bool { sections.contains { $0.status != .captured || $0.isOld(now: now) } }

    static func day(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.abbreviated).year().locale(Locale(identifier: "it_IT")))
    }

    // MARK: - Files

    static func file(in copy: URL) -> URL { copy.appendingPathComponent(WebsiteLayout.panel).appendingPathComponent(WebsiteLayout.manifest) }
    static func read(in copy: URL) -> WebsitePanel? { WebsiteJSON.read(WebsitePanel.self, file(in: copy)) }

    /// A real folder, not a link to one.
    static func isFolder(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    /// Files missing, altered or not listed. Nothing imported is not a problem.
    static func problems(in copy: URL) throws -> [String] {
        let folder = copy.appendingPathComponent(WebsiteLayout.panel)
        guard isFolder(folder.path) else { return [] }
        guard let panel = read(in: copy) else { return ["\(WebsiteLayout.panel)/\(WebsiteLayout.manifest)"] }
        let found = Set(try WebsiteTree.paths(in: folder).map { "\(WebsiteLayout.panel)/\($0)" }).subtracting(["\(WebsiteLayout.panel)/\(WebsiteLayout.manifest)"])
        return try Array(found.subtracting(panel.files.keys)) + panel.files.filter { path, file in
            let full = copy.appendingPathComponent(path).path
            return try WebsiteTree.regularFileSize(full) != file.size || WebsiteHash.hex(fileAt: full) != file.sha256
        }.map(\.key)
    }
}

extension Config {
    /// The snapshots go inside the encrypted image, not merely beside one.
    var savesEncrypted: Bool {
        encryption.setup.map { destination.path == $0.mountPoint || destination.path.hasPrefix($0.mountPoint + "/") } ?? false
    }
}
