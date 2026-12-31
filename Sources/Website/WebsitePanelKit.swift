import Darwin
import Foundation

enum WebsitePanelKitError: LocalizedError, Equatable {
    case notEncrypted, notAFolder, escaping(String), tooBig(String), nothingUsable, backupRunning, changed(String)

    var errorDescription: String? {
        switch self {
        case .notEncrypted:
            return "Il backup del Mac non è cifrato: chi ha il disco potrebbe leggere queste impostazioni. "
                + "Per importarle lo stesso aggiungi --confirm-unencrypted"
        case .notAFolder: return "Il kit deve essere una cartella che si può leggere"
        case .escaping(let file): return "«\(file)» porta fuori dalla cartella del kit: non ho importato niente"
        case .tooBig(let limit): return "Il kit è troppo grande (\(limit)): non ho importato niente"
        case .nothingUsable: return "Nella cartella non c'è nessuna sezione utilizzabile: non ho importato niente"
        case .backupRunning: return "Il backup del Mac è in corso e potrebbe leggere questa copia: riprova quando ha finito"
        case .changed(let file): return "«\(file)» è cambiato durante l'importazione: riprova"
        }
    }
}

/// Imports a "panel kit": settings a person collected in the control panel, that no visitor can see.
/// The kit is untrusted. Its files are read as data, checked, cleaned of secrets and stored under names
/// of our own; nothing is run, no link is followed, nobody is contacted.
struct WebsitePanelKit {
    struct Limits {
        var entries = 5_000
        var depth = 8
        var text = 8 << 20
        var export = 64 << 20
        var picture = 50 << 20
        var total = 500 << 20
    }

    private struct Entry {
        let path: String
        /// Nil: the manifest of the kit.
        let section: WebsitePanelSection?
        let date: Date
        var ext: String { (path as NSString).pathExtension.lowercased() }
    }
    private enum Content { case text(String), picture(sha256: String) }
    private struct Item { let entry: Entry; let ext: String; var content: Content }
    private struct Refused: Error { let reason: String }
    private struct Declaration { var status: WebsitePanel.Status?; var date: Date? }

    private static let kitManifest = "manifest.json"
    private static let binaries: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "woff", "woff2", "ttf", "otf"]
    private static let fonts: Set<String> = ["woff", "woff2", "ttf", "otf"]

    private let root: String
    private let limits: Limits
    private let now: Date
    private var secrets = WebsiteSecrets()
    private var items: [Item] = []
    private var refused: [(entry: Entry, reason: String)] = []
    private var unknown: [String] = []
    private var redactions: [(file: String, finding: WebsiteSecrets.Finding)] = []
    private var declared: [WebsitePanelSection: Declaration] = [:]
    private var total = 0
    private var entries = 0

    /// Replaces the previous import in one step, or leaves it as it was.
    static func importKit(at folder: URL, into archive: WebsiteArchive, isEncrypted: Bool, confirmed: Bool, limits: Limits = Limits(),
                          now: Date = Date(), backupIsRunning: () -> Bool, rename: WebsiteSwapGate.Rename = { renamex_np($0, $1, $2) }) throws -> WebsitePanel {
        guard isEncrypted || confirmed else { throw WebsitePanelKitError.notEncrypted }
        guard !backupIsRunning() else { throw WebsitePanelKitError.backupRunning }
        // Everything is read and checked before the archive is touched.
        var kit = try WebsitePanelKit(folder, limits, now)
        try kit.collect()
        guard kit.items.contains(where: { $0.entry.section != nil }) else { throw WebsitePanelKitError.nothingUsable }
        kit.clean()
        return try kit.store(in: archive, backupIsRunning: backupIsRunning, rename: rename)
    }

    private init(_ folder: URL, _ limits: Limits, _ now: Date) throws {
        guard let path = Self.realPath(folder.path), WebsitePanel.isFolder(path) else { throw WebsitePanelKitError.notAFolder }
        root = path
        self.limits = limits
        self.now = now
    }

    // MARK: - Reading the folder

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func isInside(_ path: String) -> Bool { path.hasPrefix(root == "/" ? root : root + "/") }

    private mutating func collect() throws {
        var found: [Entry] = []
        for name in try list("") {
            if name == Self.kitManifest { try visit(name, section: nil, depth: 1, &found) }
            else if let section = WebsitePanelSection.allCases.first(where: { ($0.file ?? $0.rawValue) == name }) {
                try visit(name, section: section, depth: 1, &found)
            } else {
                try checkLink(name)
                unknown.append(name)
            }
        }
        for entry in found {
            do { items.append(try autoreleasepool { try read(entry) }) } catch let error as Refused { refused.append((entry, error.reason)) }
        }
    }

    private mutating func list(_ path: String) throws -> [String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: path.isEmpty ? root : root + "/" + path)
            .filter { $0 != ".DS_Store" && $0 != "__MACOSX" && !$0.hasPrefix("._") }.sorted()
        entries += names.count
        guard entries <= limits.entries else { throw WebsitePanelKitError.tooBig("più di \(limits.entries) file") }
        return names
    }

    /// A link that leaves the kit condemns all of it: nobody makes one by mistake while collecting settings.
    /// Returns whether it is a link.
    @discardableResult
    private func checkLink(_ path: String) throws -> Bool {
        var info = stat()
        guard lstat(root + "/" + path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK else { return false }
        guard let target = Self.realPath(root + "/" + path), isInside(target) else { throw WebsitePanelKitError.escaping(shown(path)) }
        return true
    }

    private mutating func visit(_ path: String, section: WebsitePanelSection?, depth: Int, _ found: inout [Entry]) throws {
        var info = stat()
        guard lstat(root + "/" + path, &info) == 0 else { throw WebsitePanelKitError.changed(shown(path)) }
        let entry = Entry(path: path, section: section, date: Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)))
        if try checkLink(path) { refused.append((entry, "è un collegamento: metti nel kit il file vero")); return }
        // Only a folder section may be a folder.
        let isFolderSection = section.map { $0.file == nil } ?? false
        switch info.st_mode & S_IFMT {
        case S_IFDIR where isFolderSection:
            guard depth <= limits.depth else { refused.append((entry, "troppe cartelle una dentro l'altra")); return }
            for name in try list(path) { try visit(path + "/" + name, section: section, depth: depth + 1, &found) }
        case S_IFREG where !isFolderSection || depth > 1:
            guard section?.extensions.contains(entry.ext) ?? true else { refused.append((entry, "tipo di file non previsto qui")); return }
            found.append(entry)
        default: refused.append((entry, "non è quello che il kit prevede"))
        }
    }

    /// The very file that was looked at: not a link, not outside, whatever changed in the meantime.
    private func data(_ entry: Entry, limit: Int) throws -> Data {
        let descriptor = open(root + "/" + entry.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw Refused(reason: "non si può leggere") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat(), buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, fcntl(descriptor, F_GETPATH, &buffer) == 0 else {
            throw Refused(reason: "non si può leggere")
        }
        // F_GETPATH and realpath may spell the same folder differently: both are resolved again.
        guard let opened = Self.realPath(String(cString: buffer)), isInside(opened) else { throw WebsitePanelKitError.escaping(shown(entry.path)) }
        let tooBig = Refused(reason: "è più grande di \(Fmt.formatBytes(UInt64(limit)))")
        guard info.st_size <= limit else { throw tooBig }
        guard let data = try? handle.read(upToCount: limit + 1) ?? Data() else { throw Refused(reason: "non si può leggere") }
        guard data.count <= limit else { throw tooBig }
        return data
    }

    private mutating func read(_ entry: Entry) throws -> Item {
        let isBinary = Self.binaries.contains(entry.ext)
        let data = try data(entry, limit: isBinary ? limits.picture : entry.section == .exports ? limits.export : limits.text)
        total += data.count
        guard total <= limits.total else { throw WebsitePanelKitError.tooBig("più di \(Fmt.formatBytes(UInt64(limits.total)))") }
        if isBinary {
            guard Self.isGenuine(data, entry.ext) else { throw Refused(reason: "il contenuto non è quello di un file .\(entry.ext)") }
            return Item(entry: entry, ext: entry.ext, content: .picture(sha256: WebsiteHash.hex(data)))
        }
        guard let text = Self.text(data) else { throw Refused(reason: "non è un testo leggibile (UTF-8)") }
        guard text.contains(where: { !$0.isWhitespace }) else { throw Refused(reason: "è vuoto") }

        if entry.ext == "json" {
            guard let json = WebsiteJSONValue(Data(text.utf8)) else { throw Refused(reason: "non è JSON valido") }
            guard json != .object([:]), json != .array([]), !json.isNull else { throw Refused(reason: "è vuoto") }
            if let reason = (entry.section == .forms ? WebsitePersonalData.problem(inForms: json) : nil) ?? WebsitePersonalData.problem(in: json) {
                throw Refused(reason: reason)
            }
            if entry.section == nil { readDeclarations(json) }
            let (clean, findings) = secrets.redact(json)
            note(findings, in: entry)
            // Written again from the values: comments, repeated names and escaped letters hide nothing.
            guard let written = String(data: try WebsiteJSON.encode(clean), encoding: .utf8) else { throw Refused(reason: "non è JSON valido") }
            return Item(entry: entry, ext: "json", content: .text(written))
        }
        let isProse = ["txt", "md", "csv", "tsv"].contains(entry.ext)
        if isProse || entry.section == .exports,
           let reason = WebsitePersonalData.problem(inText: text, name: entry.section == .exports ? entry.path : nil) { throw Refused(reason: reason) }
        let (clean, findings) = secrets.redact(text, isProse: isProse)
        note(findings, in: entry)
        // A page or a script gets a name that a double click does not run.
        let ext = ["css", "svg", "xml", "csv"].contains(entry.ext) ? entry.ext : "txt"
        return Item(entry: entry, ext: ext, content: .text(clean))
    }

    /// An export may hold thousands of visitors' addresses: one line says how many.
    private mutating func note(_ findings: [WebsiteSecrets.Finding], in entry: Entry) {
        redactions += findings.filter { $0.kind != .personal }.map { (entry.path, $0) }
        let people = findings.count { $0.kind == .personal }
        if people > 0 { redactions.append((entry.path, .init(field: people == 1 ? "1 valore" : "\(people) valori", kind: .personal))) }
    }

    private static func text(_ data: Data) -> String? {
        let isUTF16 = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
        guard var text = String(data: data, encoding: isUTF16 ? .utf16 : .utf8), !text.utf8.contains(0) else { return nil }
        if text.unicodeScalars.first == "\u{FEFF}" { text.unicodeScalars.removeFirst() }
        return text
    }

    private static func isGenuine(_ data: Data, _ ext: String) -> Bool {
        let starts: [[UInt8]]
        switch ext {
        case "png": starts = [[0x89, 0x50, 0x4E, 0x47]]
        case "jpg", "jpeg": starts = [[0xFF, 0xD8, 0xFF]]
        case "gif": starts = [Array("GIF8".utf8)]
        case "webp": return data.starts(with: Array("RIFF".utf8)) && data.dropFirst(8).starts(with: Array("WEBP".utf8))
        case "woff": starts = [Array("wOFF".utf8)]
        case "woff2": starts = [Array("wOF2".utf8)]
        default: starts = [[0, 1, 0, 0], Array("OTTO".utf8), Array("true".utf8)]
        }
        return starts.contains { data.starts(with: $0) }
    }

    // MARK: - What the kit says of itself

    /// `{"date": "2027-01-31", "sections": {"design": "captured", "pages": {"status": "partial", "date": "…"}}}`
    private mutating func readDeclarations(_ json: WebsiteJSONValue) {
        func date(_ json: WebsiteJSONValue) -> Date? {
            ["date", "capturedAt", "captured_at"].lazy.compactMap { json[$0].string }.compactMap(Self.date).first { $0 <= now.addingTimeInterval(86_400) }
        }
        let common = date(json)
        var sections: [(String, WebsiteJSONValue)] = []
        if case .object(let object) = json["sections"] { sections = object.map { ($0.key, $0.value) } }
        else if let list = json["sections"].array { sections = list.compactMap { item in item["name"].string.map { ($0, item) } } }
        for section in WebsitePanelSection.allCases {
            let said = sections.first { [section.rawValue, section.file ?? section.rawValue + "/"].contains($0.0) }?.1 ?? .null
            var declaration = Declaration(status: nil, date: date(said) ?? common)
            switch (said.string ?? said["status"].string)?.lowercased() {
            case "captured", "complete", "raccolta": declaration.status = .captured
            case "missing", "mancante": declaration.status = .missing
            case nil: break
            default: declaration.status = .partial
            }
            declared[section] = declaration
        }
    }

    private static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withFullDate]
        return formatter.date(from: String(text.prefix(10)))
    }

    private func section(_ section: WebsitePanelSection) -> WebsitePanel.Section {
        let files = items.filter { $0.entry.section == section }
        let left = refused.filter { $0.entry.section == section }.count
        let said = declared[section]
        guard let newest = files.map(\.entry.date).max() else {
            let notes = left > 0 ? ["nessun file utilizzabile"] : said?.status == .captured || said?.status == .partial ? ["il kit la dichiara, ma non c'è"] : []
            return .init(section: section, status: .missing, date: nil, notes: notes)
        }
        var notes: [String] = []
        if left > 0 { notes.append(left == 1 ? "1 file lasciato fuori" : "\(left) file lasciati fuori") }
        switch said?.status {
        case .captured?: break
        case .partial?: notes.append("dichiarata parziale")
        case .missing?: notes.append("il kit la dichiara mancante, ma ci sono dei file")
        case nil: notes.append("il kit non dice se c'è tutto")
        }
        return .init(section: section, status: notes.isEmpty ? .captured : .partial, date: said?.date ?? min(newest, now), notes: notes)
    }

    // MARK: - Cleaning

    /// A password found in one file may be quoted in another one, or in the name of a file.
    private mutating func clean() {
        for index in items.indices {
            guard case .text(let text) = items[index].content else { continue }
            let (clean, findings) = secrets.sweep(text)
            guard !findings.isEmpty else { continue }
            items[index].content = .text(clean)
            redactions += findings.map { (items[index].entry.path, $0) }
        }
    }

    /// A name fit for a list: one line, no secrets, no Markdown.
    private func shown(_ text: String) -> String {
        var copy = secrets
        let clean = secrets.sweep(copy.redact(text, isProse: false).text).text
        let safe = clean.unicodeScalars.map { scalar -> Character in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: return "?"
            default: return "|`<>".unicodeScalars.contains(scalar) ? "?" : Character(scalar)
            }
        }
        return String(String(safe).prefix(200))
    }

    // MARK: - Writing

    private func store(in archive: WebsiteArchive, backupIsRunning: () -> Bool, rename: WebsiteSwapGate.Rename) throws -> WebsitePanel {
        let lock = try archive.lock()
        defer { close(lock) }
        try archive.recover()
        let fm = FileManager.default
        let old = archive.current.appendingPathComponent(WebsiteLayout.panel)
        let previous = WebsitePanel.isFolder(old.path) ? WebsitePanel.read(in: archive.current) : nil
        // `new/panel/…`, so that the paths are the same as in the copy.
        let new = archive.partial.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: new) }
        try fm.createDirectory(at: new.appendingPathComponent("\(WebsiteLayout.panel)/files"), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])

        var files: [String: WebsiteManifest.File] = [:]
        func write(_ data: Data, to path: String) throws {
            guard WebsiteLayout.isAllowed(path) else { throw WebsiteArchiveError.invalidPath(path) }
            let file = WebsiteManifest.File(sha256: WebsiteHash.hex(data), size: Int64(data.count))
            files[path] = file
            // Same bytes as last time: the same file, which the Mac backup does not copy again.
            let kept = archive.current.appendingPathComponent(path).path, target = new.appendingPathComponent(path).path
            if previous?.files[path] == file, WebsiteTree.regularFileSize(kept) == file.size, try WebsiteHash.hex(fileAt: kept) == file.sha256,
               link(kept, target) == 0 { return }
            guard fm.createFile(atPath: target, contents: data, attributes: [.posixPermissions: 0o600]) else { throw WebsiteArchiveError.system("write", errno) }
        }
        var kit: [WebsitePanel.File] = []
        for item in items {
            let path = WebsiteLayout.panelFile(item.entry.path, item.ext)
            try autoreleasepool {
                switch item.content {
                case .text(let text): try write(Data(text.utf8), to: path)
                case .picture(let sha256):
                    guard let data = try? data(item.entry, limit: limits.picture), WebsiteHash.hex(data) == sha256 else {
                        throw WebsitePanelKitError.changed(shown(item.entry.path))
                    }
                    try write(data, to: path)
                }
            }
            kit.append(.init(path: path, original: shown(item.entry.path)))
        }

        var panel = WebsitePanel(
            importedAt: now, sections: WebsitePanelSection.allCases.map(section), kit: kit, files: [:],
            redactions: redactions.map { .init(file: shown($0.file), field: shown($0.finding.field), kind: $0.finding.kind) },
            refused: refused.map { .init(file: shown($0.entry.path), reason: $0.reason) }, unknown: unknown.map(shown),
            pictures: items.filter { if case .picture = $0.content { return !Self.fonts.contains($0.ext) } else { return false } }.count)
        try write(Data(Self.reenterText(panel).utf8), to: "\(WebsiteLayout.panel)/\(WebsitePanel.reenter)")
        panel.files = files
        guard fm.createFile(atPath: WebsitePanel.file(in: new).path, contents: try WebsiteJSON.encode(panel), attributes: [.posixPermissions: 0o600]) else {
            throw WebsiteArchiveError.system("write", errno)
        }

        guard !backupIsRunning() else { throw WebsitePanelKitError.backupRunning }
        try fm.createDirectory(at: archive.current, withIntermediateDirectories: true)
        var info = stat()
        let exists = lstat(old.path, &info) == 0
        // In one step; the old import ends up in `new`, which is deleted.
        guard rename(new.appendingPathComponent(WebsiteLayout.panel).path, old.path, UInt32(exists ? RENAME_SWAP : RENAME_EXCL)) == 0 else {
            throw WebsiteArchiveError.system("renamex_np", errno)
        }
        Log.info("Website \(archive.siteID): panel settings imported, \(kit.count) files, \(panel.redactions.count) values taken out, \(panel.refused.count) files refused")
        return panel
    }

    private static func reenterText(_ panel: WebsitePanel) -> String {
        func table(_ rows: [WebsitePanel.Redaction]) -> String {
            guard !rows.isEmpty else { return "Niente." }
            return "| File | Campo | Tipo |\n| --- | --- | --- |\n" + rows.map { "| \($0.file) | \($0.field) | \($0.kind.title) |" }.joined(separator: "\n")
        }
        return """
        # Valori da reinserire a mano

        Tolti durante l'importazione: qui c'è dove stavano, mai il valore. Nei file al loro posto c'è `[REDACTED:tipo]`.
        La ricerca è automatica e può non riconoscere tutto. Le immagini (\(panel.pictures)) non sono state controllate.

        \(table(panel.redactions.filter { $0.kind != .personal }))

        ## Dati personali tolti, da non reinserire

        \(table(panel.redactions.filter { $0.kind == .personal }))

        """
    }
}
