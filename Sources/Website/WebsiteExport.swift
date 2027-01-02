import Darwin
import Foundation

enum WebsiteExportError: LocalizedError, Equatable {
    case noPage(String), notSaved(String, String), noSection(String), nothing
    case targetNotEmpty(String), noParent(String), targetInside(String), cancelled

    var errorDescription: String? {
        switch self {
        case .noPage(let path): return "Nella copia non c'è la pagina «\(path)»"
        case .notSaved(let path, let why): return "La pagina «\(path)» non è nella copia: \(why)"
        case .noSection(let path): return "Nella copia non c'è nessuna pagina sotto «\(path)»"
        case .nothing: return "Nessuna pagina esportata: i file della copia non sono leggibili. Prova da uno snapshot con --snapshot"
        case .targetNotEmpty(let path): return "«\(path)» esiste già e non è una cartella vuota: scegline un'altra"
        case .noParent(let path): return "La cartella «\(path)» non esiste"
        case .targetInside(let path): return "Non esporto dentro «\(path)»: scegli una cartella fuori dalle copie e dai backup"
        case .cancelled: return "Esportazione interrotta: nessuna cartella è stata lasciata"
        }
    }
}

/// Writes a folder from which a person or an agent can rebuild a page, a section or the whole site, on any
/// platform. Everything comes from a saved copy: no request to anybody. What the copy does not know is
/// said in `GAPS.md`, never filled in.
final class WebsiteExport {
    enum Scope: Equatable { case all, page(String), section(String) }

    struct Options {
        var scope = Scope.all
        /// The Mac snapshot the copy comes from; nil is the copy on this Mac.
        var snapshot: String?
        var wordPress = false
        var now = Date()
        var version = CLIHandler.version
        var isCancelled: () -> Bool = { false }
        /// Never written in: the copies and the backups.
        var forbidden: [URL] = []
    }

    struct Result: Equatable {
        var pages = 0
        var files = 0
        var bytes: Int64 = 0
        var gaps = 0
        /// Pages asked for that could not be read.
        var unread = 0
        var hasPanel = false
        /// Articles in the WordPress file; nil when it was not asked for.
        var posts: Int?
    }

    static let wordPressFile = "wordpress-EXPERIMENTAL.xml"

    let copy: WebsiteCopy
    let options: Options
    private let target: URL
    private var gaps = WebsiteGaps()
    private var result = Result()
    /// Page id → its folder in `pages/`.
    private var folders: [String: String] = [:]
    private var assetNames = WebsiteReadableNames()
    /// Hash → name in `assets/`; nil when the file is damaged or missing.
    private var placed: [String: String?] = [:]
    /// Addresses the exported pages use or link.
    private var mentioned: Set<String> = []
    private var posts: [WebsiteWordPress.Post] = []

    /// `folder` must not exist, or be empty. It appears only when complete.
    static func write(_ copy: WebsiteCopy, _ options: Options, to folder: URL) throws -> Result {
        let folder = folder.standardizedFileURL
        let parent = folder.deletingLastPathComponent()
        guard let real = realPath(parent.path) else { throw WebsiteExportError.noParent(parent.path) }
        let start: String = real == "/" ? "" : real
        let path: String = (realPath(folder.path) ?? "\(start)/\(folder.lastPathComponent)").lowercased()
        for place in options.forbidden {
            guard let inside = realPath(place.path)?.lowercased() else { continue }
            if path == inside || path.hasPrefix(inside + "/") { throw WebsiteExportError.targetInside(place.path) }
        }
        var info = stat()
        if lstat(folder.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR, try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty else {
                throw WebsiteExportError.targetNotEmpty(folder.path)
            }
        }
        let partial = parent.appendingPathComponent(".\(folder.lastPathComponent).parziale-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: partial) }
        let export = WebsiteExport(copy, options, partial)
        try export.write()
        guard copy.isStillThere else { throw WebsiteCopyError.changed }
        // Takes the place of an empty folder, never of a full one.
        guard rename(partial.path, folder.path) == 0 else { throw WebsiteArchiveError.system("rename", errno) }
        return export.result
    }

    private static func realPath(_ path: String) -> String? {
        realpath(path, nil).map { path in defer { free(path) }; return String(cString: path) }
    }

    private init(_ copy: WebsiteCopy, _ options: Options, _ target: URL) { (self.copy, self.options, self.target) = (copy, options, target) }

    // MARK: - What to export

    private var isWhole: Bool { options.scope == .all }

    private func selected() throws -> [WebsitePage] {
        switch options.scope {
        case .all: return copy.pages.filter { $0.status == .ok }
        case .page(let path):
            guard let page = find(path) else { throw WebsiteExportError.noPage(path) }
            switch page.status {
            case .ok, .removed: return [page]
            case .redirect, .offsite: throw WebsiteExportError.notSaved(path, "è solo un rinvio a un altro indirizzo")
            case .notFound: throw WebsiteExportError.notSaved(path, "il sito rispondeva «non trovata»")
            case .error: throw WebsiteExportError.notSaved(path, "non è stato possibile leggerla")
            }
        case .section(let path):
            // Without the page of the section too: some sites have none.
            guard let url = address(path), !url.hasQuery else { throw WebsiteExportError.noSection(path) }
            let root = Self.folded(url.path)
            let prefix = root.hasSuffix("/") ? root : root + "/"
            var isInside: [String: Bool] = [:]
            func isIn(_ page: WebsitePage) -> Bool {
                var chain: [String] = [], next: WebsitePage? = page, answer = false
                while let page = next, chain.count < 32 {
                    if let known = isInside[page.id] { answer = known; break }
                    chain.append(page.id)
                    let own = WebsiteURL(page.url).map { Self.folded($0.path) } ?? ""
                    if own == root || own.hasPrefix(prefix) { answer = true; break }
                    next = page.parent.flatMap { copy[$0] }
                }
                for id in chain { isInside[id] = answer }
                return answer
            }
            let pages = copy.pages.filter { $0.status == .ok && isIn($0) }
            guard !pages.isEmpty else { throw WebsiteExportError.noSection(path) }
            return pages
        }
    }

    /// `/about`, `about` or the whole address.
    private func address(_ path: String) -> WebsiteURL? {
        let text = path.contains("://") || path.hasPrefix("/") ? path : "/" + path
        return copy.site.resolve(text).flatMap { copy.isOwn($0) ? $0 : nil }
    }

    /// An accent can be written in two ways: the keyboard gives one, the site may use the other.
    private static func folded(_ path: String) -> String {
        let text = (path.removingPercentEncoding ?? path).precomposedStringWithCanonicalMapping
        return text.count > 1 && text.hasSuffix("/") ? String(text.dropLast()) : text
    }

    private func find(_ path: String) -> WebsitePage? {
        guard let url = address(path) else { return nil }
        if let page = copy[url.id] { return page }
        let wanted: String = Self.folded(url.pathAndQuery)
        let same = copy.pages.filter { page in
            guard let other = WebsiteURL(page.url) else { return false }
            return Self.folded(other.pathAndQuery) == wanted
        }
        return same.count == 1 ? same[0] : nil
    }

    // MARK: - Writing

    private func write() throws {
        let pages = try selected()
        for name in ["pages", "assets"] { try makeFolder(name) }
        var names = WebsiteReadableNames()
        for page in pages { folders[page.id] = names.unique(WebsiteReadableNames.page(page)) }
        var exported: [WebsitePage] = []
        for page in pages {
            if options.isCancelled() { throw WebsiteExportError.cancelled }
            let folder = folders[page.id]!
            do {
                try autoreleasepool { try write(page, in: folder) }
                exported.append(page)
            } catch let error where Self.isAboutTheCopy(error) {
                try? FileManager.default.removeItem(at: target.appendingPathComponent("pages/" + folder))
                gaps.add(.pages, "\(Self.code(page.url)): non esportata. \(error.localizedDescription)")
                folders[page.id] = nil
                result.unread += 1
            }
        }
        guard !exported.isEmpty else { throw WebsiteExportError.nothing }
        result.pages = exported.count
        noteCopy(exported)
        try writeSite(exported)
        try writePanel()
        if options.wordPress {
            result.posts = posts.count
            if posts.isEmpty { gaps.add(.pages, "Nessun articolo riconosciuto: il file per WordPress non è stato scritto") }
            else { try write(Data(WebsiteWordPress.file(posts, site: copy.site, title: siteTitle).utf8), to: Self.wordPressFile) }
        }
        try write(Data(gaps.text(pages: exported.count).utf8), to: "GAPS.md")
        try write(Data(WebsiteRebuildGuide(
            scope: options.scope, site: copy.manifest.siteURL, copiedAt: copy.manifest.finishedAt, snapshot: options.snapshot, pages: exported.count,
            hasPanel: result.hasPanel, posts: result.posts ?? 0, isEmptyOfForms: !hasForms).text.utf8), to: "REBUILD.md")
        result.gaps = gaps.count
    }

    private var siteTitle: String?
    private var hasForms = false

    /// A damaged file is told and left out; a full disk stops everything.
    private static func isAboutTheCopy(_ error: Error) -> Bool {
        switch error {
        case is WebsiteCopyError: return true
        case let error as WebsiteArchiveError:
            switch error {
            case .damagedAsset, .missingFile, .invalidPath, .invalidPage: return true
            default: return false
            }
        default: return false
        }
    }

    /// Text of the site inside our own: on one line, and unable to look like anything else.
    static func code(_ text: String) -> String {
        "`" + text.split(whereSeparator: \.isWhitespace).joined(separator: " ").replacingOccurrences(of: "`", with: "'").replacingOccurrences(of: "|", with: "¦") + "`"
    }

    private func makeFolder(_ path: String) throws {
        try FileManager.default.createDirectory(at: target.appendingPathComponent(path), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func write(_ data: Data, to path: String) throws {
        let file = target.appendingPathComponent(path)
        try data.write(to: file, options: .withoutOverwriting)
        chmod(file.path, 0o600)
        count(Int64(data.count))
    }
    private func write<T: Encodable>(_ value: T, to path: String) throws { try write(WebsiteJSON.encode(value), to: path) }
    private func count(_ bytes: Int64) {
        result.files += 1
        result.bytes += bytes
    }

    // MARK: - Files of the pages

    /// The name in `assets/`. A style sheet is written with the names of the files it uses, which follow it.
    private func place(_ asset: WebsiteAsset, _ url: WebsiteURL?, _ rewriter: WebsitePageRewriter?) throws -> String? {
        if let done = placed[asset.sha256] { return done }
        let ext = WebsitePageRewriter.fileExtension(asset)
        let name = assetNames.unique(WebsiteReadableNames.asset(asset), ext: ext)
        // Before reading it: style sheets can import each other in a circle.
        placed[asset.sha256] = name
        do {
            if ext == "css", let url, let rewriter {
                let text = String(decoding: try copy.data(asset.path), as: UTF8.self)
                try write(Data(rewriter.css(text, base: url, isStyleSheet: true).utf8), to: "assets/" + name)
            } else {
                try copy.copy(asset.path, to: target.appendingPathComponent("assets/" + name))
                count(asset.size)
            }
            return name
        } catch let error where Self.isAboutTheCopy(error) {
            placed[asset.sha256] = .some(nil)
            gaps.add(.files, "\(Self.code(asset.urls.first ?? asset.sha256)): \(error.localizedDescription)")
            return nil
        }
    }

    /// The same data, with where each file is: `file` beside every `sha256`.
    private func withFiles(_ value: WebsiteJSONValue, from start: String) -> WebsiteJSONValue {
        switch value {
        case .array(let list): return .array(list.map { withFiles($0, from: start) })
        case .object(var object):
            object = object.mapValues { withFiles($0, from: start) }
            if let sha256 = object["sha256"]?.string {
                let name: String? = placed[sha256] ?? nil
                object["file"] = name.map { WebsiteJSONValue.string(start + $0) } ?? WebsiteJSONValue.null
            }
            return .object(object)
        default: return value
        }
    }

    private static func json<T: Encodable>(_ value: T) throws -> WebsiteJSONValue { WebsiteJSONValue(try WebsiteJSON.encode(value)) ?? .null }

    // MARK: - One page

    private func write(_ page: WebsitePage, in folder: String) throws {
        let details = try copy.json(WebsitePageDetails.self, copy.path(page, "page.json"))
        let raw = try copy.data(copy.path(page, WebsiteLayout.rawHTML))
        guard let url = WebsiteURL(details.url) else { throw WebsiteArchiveError.invalidPage(details.url) }
        let html = WebsiteHTML(raw, contentType: details.contentType ?? "")
        let path = "pages/\(folder)/"
        try makeFolder("pages/" + folder)

        let rewriter = WebsitePageRewriter(details, html, base: WebsiteReferences(html, base: url).base, assets: copy.assets, use: .reading,
                                           link: { [unowned self] in self.folder(of: $0).map { "../\($0)/page.html" } }) { [unowned self] rewriter, asset, url, isInStyleSheet in
            try place(asset, url, rewriter).map { isInStyleSheet ? $0 : "../../assets/" + $0 }
        }
        // The scripts every site of the platform has are of no use elsewhere.
        let scripts = Set(details.scripts.compactMap { $0.src.flatMap { WebsiteURL($0)?.secured.absolute } })
        for file in details.assets {
            guard let sha256 = file.sha256, let asset = copy.assets[sha256] else {
                gaps.add(.files, "\(Self.code(file.url)): non è nella copia", in: folder)
                continue
            }
            if WebsitePageRewriter.fileExtension(asset) == "js", !scripts.contains(file.url) { continue }
            _ = try place(asset, WebsiteURL(file.url), rewriter)
        }
        // Opened in a browser it asks nothing to anybody and runs nothing.
        let policy = "default-src 'none'; img-src file: 'self' data:; style-src file: 'self' data: 'unsafe-inline'; font-src file: 'self' data:; media-src file: 'self' data:; form-action 'none'; base-uri 'none'"
        try write(Data(rewriter.page(head: "<meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"\(policy)\">").utf8), to: path + "page.html")

        var shots: [WebsiteScreen: String] = [:]
        for screen in WebsiteScreen.allCases where details.screenshots?[screen] != nil {
            let file = [screen.file, screen.oldFile].first { copy.manifest.files[copy.path(page, $0)] != nil } ?? screen.file
            let source = copy.path(page, file)
            do {
                try copy.copy(source, to: target.appendingPathComponent(path + file))
                count(copy.manifest.files[source]?.size ?? 0)
                shots[screen] = file
            } catch let error where Self.isAboutTheCopy(error) {
                gaps.add(.files, "Immagine della pagina (\(screen.rawValue)): \(error.localizedDescription)", in: folder)
            }
        }
        try writeStyles(page, details, in: folder)
        try write(withFiles(Self.json(details), from: "../../assets/"), to: path + "page.json")
        try write(Data(markdown(details).utf8), to: path + "page.md")
        try write(acceptance(details, shots), to: path + "acceptance.json")

        note(details, page, folder)
        if options.wordPress, WebsiteWordPress.isPost(details) { posts.append(try .init(details, base: url, assets: copy.assets, isOwn: copy.isOwn)) }
    }

    private static let saved = try! NSRegularExpression(pattern: #"\.\./\.\./assets/[0-9a-f]{2}/([0-9a-f]{64})\.[a-z0-9]+"#)

    /// The rules of this page only, with the files of this folder.
    private func writeStyles(_ page: WebsitePage, _ details: WebsitePageDetails, in folder: String) throws {
        let source = copy.path(page, WebsiteLayout.pageStyles)
        guard copy.manifest.files[source] != nil else {
            if details.screenshots != nil, details.layout == nil, !details.unknown.contains(where: { $0.field == "screenshots.layout" }) {
                gaps.add(.files, "Misure della pagina e `\(WebsiteLayout.pageStyles)`: non ci sono, questa copia è stata fatta quando ancora non si raccoglievano. Le avrà la prossima", in: folder)
            }
            return
        }
        do {
            let text = String(decoding: try copy.data(source), as: UTF8.self)
            let local = WebsiteProbe.replace(Self.saved, in: text) { sha256 in (placed[sha256] ?? nil).map { "../../assets/" + $0 } ?? "data:," }
            let note = "/* Le regole dei fogli di stile del sito che riguardano questa pagina, come le ha lette WebKit. */\n"
            try write(Data((note + local + "\n").utf8), to: "pages/\(folder)/\(WebsiteLayout.pageStyles)")
        } catch let error where Self.isAboutTheCopy(error) {
            gaps.add(.files, "`\(WebsiteLayout.pageStyles)`: \(error.localizedDescription)", in: folder)
        }
    }

    private func folder(of url: WebsiteURL) -> String? { copy.isOwn(url) ? folders[url.id] : nil }

    private func note(_ details: WebsitePageDetails, _ page: WebsitePage, _ folder: String) {
        if page.status == .removed { gaps.add(.pages, "Questa pagina non è più sul sito dal \(page.removedOn ?? "?"): è l'ultima versione salvata", in: folder) }
        for unknown in details.unknown { gaps.add(unknown, in: folder) }
        for warning in details.warnings { gaps.add(.warnings, Self.code(warning), in: folder) }
        for host in Set(details.embeds.compactMap { WebsiteURL($0)?.host }).sorted() {
            gaps.add(.thirdParty, "\(Self.code(host))\(WebsiteCode.service(host).map { " (\($0))" } ?? ""): fornito da altri, c'è solo l'indirizzo", in: folder)
        }
        for font in details.fonts ?? [] where font.isUsed != false {
            let name = Self.code(font.family)
            switch font.status {
            case .missing: gaps.add(.fonts, "Manca il font \(name): il suo file non è nella copia. Le immagini della pagina mostrano un altro font, e le misure del testo possono essere diverse", in: folder)
            case .unusable: gaps.add(.fonts, "Il font \(name) è nella copia, ma il suo file non si legge: le immagini della pagina ne mostrano un altro", in: folder)
            case .system where !Self.commonFonts.contains(font.family.lowercased()):
                gaps.add(.fonts, "Il font \(name) non viene dal sito: le immagini lo mostrano perché è installato su questo Mac", in: folder)
            case .system, .archived: break
            }
        }
        let images = details.blocks.flatMap(\.images)
        let unsure = images.filter { $0.sha256 != nil && $0.resolution?.isConfirmed != true }.count
        if unsure > 0 { gaps.add(.files, "Immagini di cui non è confermato che siano alla massima risoluzione", in: folder) }
        if details.blocks.contains(where: { $0.form != nil || $0.type == "form" }) {
            hasForms = true
            gaps.add(.forms, "Modulo: dove arrivano le risposte, chi viene avvisato e il messaggio di conferma non sono pubblici", in: folder)
        }
        mentioned.formUnion(details.assets.map(\.url))
        mentioned.formUnion(details.links)
    }

    /// On nearly every computer: nothing to look for.
    private static let commonFonts: Set<String> = [
        "arial", "arial black", "helvetica", "helvetica neue", "times", "times new roman", "georgia", "verdana", "tahoma", "trebuchet ms",
        "courier", "courier new", "impact", "palatino",
    ]

    // MARK: - Text of a page

    private static let markdownTarget = try! NSRegularExpression(pattern: #"\]\((<[^>\n]*>|[^)\s]+)\)"#)

    /// Addresses of saved files and exported pages become paths in this folder.
    private func local(_ markdown: String, _ files: [String: String]) -> String {
        var out = "", cursor = markdown.startIndex
        for match in Self.markdownTarget.matches(in: markdown, range: NSRange(markdown.startIndex..., in: markdown)) {
            guard let range = Range(match.range(at: 1), in: markdown) else { continue }
            let address = markdown[range].trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            guard let url = WebsiteURL(address), let new = files[url.secured.absolute] ?? folder(of: url).map({ "../\($0)/page.md" }) else { continue }
            out += markdown[cursor..<range.lowerBound] + new
            cursor = range.upperBound
        }
        return out + markdown[cursor...]
    }

    private func files(_ details: WebsitePageDetails) -> [String: String] {
        var files: [String: String] = [:]
        for file in details.assets { if let sha256 = file.sha256, let name = placed[sha256] ?? nil { files[file.url] = "../../assets/" + name } }
        return files
    }

    private func markdown(_ details: WebsitePageDetails) -> String {
        let files = files(details)
        func line(_ text: String) -> String { WebsiteMarkdown.escape(text.split(whereSeparator: \.isWhitespace).joined(separator: " ")) }
        var parts = ["# " + line(details.itemTitle ?? details.title)]
        var facts = ["Indirizzo: <\(details.url)>"]
        for (name, value) in [("Pubblicata", details.published), ("Aggiornata", details.updated), ("Autore", details.author),
                              ("Etichette", details.tags?.joined(separator: ", ")), ("Categorie", details.categories?.joined(separator: ", ")),
                              ("Precedente", details.previous.map(Self.describe)), ("Successivo", details.next.map(Self.describe)),
                              ("Descrizione", details.seoDescription ?? details.description)] as [(String, String?)] {
            if let value, !value.isEmpty { facts.append("\(name): \(line(value))") }
        }
        parts += [facts.map { "- " + $0 }.joined(separator: "\n"), "---"]
        for block in details.blocks {
            var text = [local(block.markdown, files)]
            for video in block.videos ?? [] {
                let poster = video.poster.flatMap { files[WebsiteURL($0.url)?.secured.absolute ?? ""] }
                text.append("Video\(video.title.map { " «\(line($0))»" } ?? "")\(video.provider.map { " (\(line($0)))" } ?? ""): <\(video.url)>\(poster.map { ", copertina \($0)" } ?? "")")
            }
            for image in block.images {
                guard let file = files[WebsiteURL(image.url)?.secured.absolute ?? ""], !text[0].contains(file) else { continue }
                text.append("![\(line(image.alt ?? ""))](\(file))")
            }
            text += block.embeds.filter { !text[0].contains($0) }.map { "Contenuto fornito da altri: <\($0)>" }
            if let form = block.form {
                // In small steps: as one expression, the compiler of Xcode 16 gives up on it.
                var rows: [String] = ["Modulo:"]
                for field in form.fields {
                    let name: String = line(field.label ?? field.name ?? "campo senza nome")
                    let required: String = field.isRequired ? ", obbligatorio" : ""
                    var row: String = "- \(name) (\(line(field.type))\(required))"
                    if let options = field.options { row += ": " + options.map(line).joined(separator: ", ") }
                    rows.append(row)
                }
                if let submit = form.submit { rows.append("- pulsante: \(line(submit))") }
                text.append(rows.joined(separator: "\n"))
            }
            var written = text.filter { !$0.isEmpty }.joined(separator: "\n\n")
            if block.isHidden == true, !written.isEmpty { written = "*(Nascosto nella pagina)*\n\n" + written }
            if !written.isEmpty { parts.append(written) }
        }
        return parts.joined(separator: "\n\n") + "\n"
    }

    private static func describe(_ link: WebsiteBlock.Link) -> String { link.text.isEmpty ? link.url : "\(link.text) (\(link.url))" }

    // MARK: - Acceptance

    /// The page's own part, as a visitor finds it. What only the drawing did not show (a closed tab) stays.
    private static func isToRebuild(_ block: WebsiteBlock) -> Bool {
        if block.isHidden == true, block.hiddenBy != WebsiteBlock.notDrawn { return false }
        return block.region != .header && block.region != .footer
    }

    private func checks(_ layout: WebsitePageLayout.Screen?) -> WebsiteJSONValue {
        guard let layout else { return .null }
        func around(_ value: Double, _ tolerance: Double) -> WebsiteJSONValue {
            .object(["value": .number(value), "min": .number((value * (1 - tolerance)).rounded()), "max": .number((value * (1 + tolerance)).rounded())])
        }
        let lists = layout.lists.map { list -> WebsiteJSONValue in
            .object(["selector": .string(list.selector), "items": .int(Int64(list.items)), "columns": .int(Int64(list.columns)), "isCollection": .bool(list.isCollection)])
        }
        let header = layout.header.map { header -> WebsiteJSONValue in
            .object(["isTransparent": header.isTransparent.map { .bool($0) } ?? .null, "position": .string(header.position), "height": .number(header.box.height)])
        }
        return .object(["width": .int(Int64(layout.width)), "pageHeight": around(Double(layout.height), 0.15),
                        "contentWidth": layout.content.map { around($0.width, 0.1) } ?? .null, "header": header ?? .null, "lists": .array(lists)])
    }

    /// What the rebuilt page must have. `null` is "the public page does not say".
    private func acceptance(_ details: WebsitePageDetails, _ shots: [WebsiteScreen: String]) -> WebsiteJSONValue {
        func text(_ value: String?) -> WebsiteJSONValue { value.map { .string($0) } ?? .null }
        func number(_ value: Int) -> WebsiteJSONValue { .int(Int64(value)) }
        let files = files(details), blocks = details.blocks.filter(Self.isToRebuild)
        var words: [Substring] = [], headings: [WebsiteJSONValue] = []
        let pieces = blocks.map { WebsiteHTML(fragment: $0.html) }
        let plain = pieces.map { $0.plainText($0.all) }.filter { !$0.isEmpty }.joined(separator: " ").precomposedStringWithCanonicalMapping
        words = plain.split(separator: " ")
        for piece in pieces {
            for node in piece.all {
                guard let name = piece.tag(node)?.name, name.count == 2, name.first == "h", let level = Int(name.dropFirst()), (1...6).contains(level) else { continue }
                headings.append(.object(["level": number(level), "text": .string(piece.plainText(piece.subtree(node)))]))
            }
        }
        var links: [String: [WebsiteJSONValue]] = ["internal": [], "external": [], "other": []]
        for link in blocks.flatMap(\.links) {
            let url = WebsiteURL(link.url)
            var entry: [String: WebsiteJSONValue] = ["text": .string(link.text), "url": .string(link.url)]
            let isOwn = url.map(copy.isOwn) ?? false
            if isOwn { entry["page"] = text(url.flatMap(folder)) }
            if let file = url.flatMap({ files[$0.secured.absolute] }) { entry["file"] = .string(file) }
            let kind: String = url == nil ? "other" : isOwn ? "internal" : "external"
            links[kind]!.append(.object(entry))
        }
        let images = blocks.flatMap(\.images)
        func reference(_ screen: WebsiteScreen) -> WebsiteJSONValue {
            guard let file = shots[screen], let shot = details.screenshots?[screen] else { return .null }
            return .object(["file": .string(file), "width": number(shot.width), "height": number(shot.height), "isCut": .bool(shot.isCut),
                            "imagesNotLoaded": number(shot.imagesNotLoaded)])
        }
        // One part at a time: a single nested literal is slow to compile.
        let plainText: [String: WebsiteJSONValue] = ["plain": .string(plain), "sha256": .string(WebsiteHash.hex(Data(plain.utf8))), "words": number(words.count)]
        let pictures: [WebsiteJSONValue] = images.map { image -> WebsiteJSONValue in
            let address: String = WebsiteURL(image.url)?.secured.absolute ?? ""
            return .object(["file": text(files[address]), "url": .string(image.url), "alt": text(image.alt), "caption": text(image.caption)])
        }
        let forms: [WebsiteJSONValue] = blocks.compactMap(\.form).map { form -> WebsiteJSONValue in
            .object(["fields": number(form.fields.count), "submit": text(form.submit)])
        }
        let social: [String: WebsiteJSONValue] = details.social.mapValues { WebsiteJSONValue.string($0) }
        let seo: [String: WebsiteJSONValue] = [
            "title": text(details.seoTitle), "description": text(details.seoDescription ?? details.description),
            "canonical": text(details.canonical), "robots": text(details.robots), "language": text(details.language), "social": .object(social),
        ]
        func list(_ value: [String]?) -> WebsiteJSONValue { value.map { .array($0.map { .string($0) }) } ?? .null }
        func neighbour(_ link: WebsiteBlock.Link?) -> WebsiteJSONValue {
            link.map { .object(["text": .string($0.text), "url": .string($0.url), "page": text(WebsiteURL($0.url).flatMap(folder))]) } ?? .null
        }
        let article: [String: WebsiteJSONValue] = [
            "published": text(details.published), "author": text(details.author), "tags": list(details.tags), "categories": list(details.categories),
            "previous": neighbour(details.previous), "next": neighbour(details.next),
        ]
        let layout: [String: WebsiteJSONValue] = ["desktop": checks(details.layout?.desktop), "mobile": checks(details.layout?.mobile)]
        let all: [String: WebsiteJSONValue] = [
            "article": .object(article), "layout": .object(layout), "blocksLeftOut": number(details.blocks.count - blocks.count),
            "version": .int(1), "url": .string(details.url), "title": .string(details.title), "itemTitle": text(details.itemTitle),
            "text": .object(plainText), "headings": .array(headings), "links": .object(links.mapValues { WebsiteJSONValue.array($0) }),
            "images": .object(["count": number(images.count), "items": .array(pictures)]), "forms": .array(forms), "seo": .object(seo),
            "reference": .object(["desktop": reference(.desktop), "mobile": reference(.mobile)]),
        ]
        return .object(all)
    }

    // MARK: - The site

    private func noteCopy(_ exported: [WebsitePage]) {
        let manifest = copy.manifest
        if !manifest.complete { gaps.add(.copy, "La copia è parziale: il sito non è mai stato letto tutto") }
        else if let whole = manifest.wholeCrawlAt, whole != manifest.finishedAt {
            gaps.add(.copy, "Il sito intero è stato letto il \(whole.formatted(.iso8601)); dopo, solo una parte")
        }
        if manifest.robots?.policy == .respect { gaps.add(.copy, "robots.txt è stato rispettato: le pagine che vieta di leggere non sono nella copia, e non se ne conosce il numero") }
        for failure in manifest.failures ?? [] where isWhole || mentioned.contains(failure.url) || exported.contains(where: { $0.url == failure.url }) {
            gaps.add(.pages, "\(Self.code(failure.url)): non letto (\(Self.code(failure.reason)))")
        }
        for warning in manifest.warnings ?? [] { gaps.add(.warnings, "\(Self.code(warning)) (dell'intera copia)") }
        guard isWhole else { return }
        for page in copy.pages {
            switch page.status {
            case .removed: gaps.add(.pages, "\(Self.code(page.url)): non è più sul sito dal \(page.removedOn ?? "?"), non esportata. L'ultima versione si può esportare da sola")
            case .notFound: gaps.add(.pages, "\(Self.code(page.url)): collegata dal sito, che rispondeva «non trovata»")
            case .error: gaps.add(.pages, "\(Self.code(page.url)): non è stato possibile leggerla")
            case .ok, .redirect, .offsite: break
            }
        }
    }

    private func writeSite(_ exported: [WebsitePage]) throws {
        func part<T: Codable>(_ type: T.Type, _ name: String) throws -> T? {
            do { return try copy.json(type, "site/" + name) } catch let error where Self.isAboutTheCopy(error) {
                gaps.add(.site, "`\(name)`: \(error.localizedDescription)")
                return nil
            }
        }
        let settings = try part(WebsiteSettings.self, "settings.json"), navigation = try part(WebsiteNavigation.self, "navigation.json")
        let languages = try part(WebsiteLanguages.self, "languages.json")
        var redirects = try part(WebsiteRedirectList.self, "redirects.json"), code = try part(WebsiteCode.self, "code.json")
        siteTitle = settings?.title
        for unknown in settings?.unknown ?? [] { gaps.add(unknown) }
        for unknown in languages?.unknown ?? [] { gaps.add(unknown) }
        for unknown in code?.unknown ?? [] { gaps.add(unknown) }
        // The footer is of every page, but was read from one.
        for image in navigation?.footer.flatMap(\.images) ?? [] {
            if let asset = image.sha256.flatMap({ copy.assets[$0] }) { _ = try place(asset, nil, nil) }
        }
        if !isWhole {
            let ids = Set(exported.map(\.id))
            func isUsed(_ pages: WebsiteCode.Pages) -> Bool { pages.isEveryPage || !ids.isDisjoint(with: pages.ids) }
            code?.scripts.removeAll { !isUsed($0.pages) }
            code?.analytics.removeAll { !isUsed($0.pages) }
            code?.widgets.removeAll { !isUsed($0.pages) }
            code?.styleSheets.removeAll { !isUsed($0.pages) }
            redirects?.redirects.removeAll { redirect in ![redirect.from, redirect.to].contains { WebsiteURL($0).map { ids.contains($0.id) } ?? false } }
        }
        func text(_ value: String?) -> WebsiteJSONValue { value.map { .string($0) } ?? .null }
        let manifest = copy.manifest
        let pages = (isWhole ? copy.pages : exported).map { page -> WebsiteJSONValue in
            .object(["id": .string(page.id), "url": .string(page.url), "title": .string(page.title), "status": .string(page.status.rawValue),
                     "folder": text(folders[page.id].map { "pages/" + $0 }), "parent": text(page.parent), "order": page.order.map { .int(Int64($0)) } ?? .null])
        }
        let assets = placed.compactMap { sha256, name -> (String, WebsiteAsset)? in name.flatMap { name in copy.assets[sha256].map { (name, $0) } } }
            .sorted { $0.0 < $1.0 }.map { name, asset -> WebsiteJSONValue in
                .object(["file": .string("assets/" + name), "contentType": .string(asset.contentType), "size": .int(asset.size), "urls": .array(asset.urls.map { .string($0) })])
            }
        let scope: WebsiteJSONValue
        switch options.scope {
        case .all: scope = .object(["kind": .string("all")])
        case .page(let path): scope = .object(["kind": .string("page"), "path": .string(path)])
        case .section(let path): scope = .object(["kind": .string("section"), "path": .string(path)])
        }
        try write(WebsiteJSONValue.object([
            "version": .int(1), "address": .string(manifest.siteURL), "scope": scope, "platform": .string(manifest.adapter),
            "copiedAt": .string(manifest.finishedAt.formatted(.iso8601)), "exportedAt": .string(options.now.formatted(.iso8601)),
            "snapshot": text(options.snapshot), "tool": .string("\(AppIdentity.name) \(options.version)"), "isCompleteCopy": .bool(manifest.complete),
            "settings": try settings.map(Self.json) ?? .null,
            "navigation": try navigation.map { withFiles(try Self.json($0), from: "assets/") } ?? .null,
            "languages": try languages.map(Self.json) ?? .null, "redirects": try redirects.map { try Self.json($0.redirects) } ?? .null,
            "code": try code.map { withFiles(try Self.json($0), from: "assets/") } ?? .null,
            "pages": .array(pages), "assets": .array(assets),
        ]), to: "site.json")
    }

    // MARK: - Control panel

    /// For a part of the site, only what a page depends on: domains, services and exports stay out.
    private static let panelOfAPart: Set<WebsitePanelSection> = [.design, .codeInjection, .pages, .forms]

    private func writePanel() throws {
        let folder = copy.folder.appendingPathComponent(WebsiteLayout.panel).path
        guard let panel = WebsitePanel.read(in: copy.folder) else {
            return gaps.add(.panel, WebsitePanel.isFolder(folder) ? "L'elenco delle impostazioni importate è rovinato: non sono state esportate"
                : "Le impostazioni del pannello non sono mai state importate: CSS scritto a mano, codice aggiunto, bozze, pagine protette, moduli, domini e servizi collegati non sono qui")
        }
        result.hasPanel = true
        try makeFolder(WebsiteLayout.panel)
        var names: [String: WebsiteReadableNames] = [:], files: [WebsiteJSONValue] = []
        for file in panel.kit {
            let parts = file.original.split(separator: "/").map(String.init)
            guard let first = parts.first, let last = parts.last,
                  let section = WebsitePanelSection.allCases.first(where: { $0.rawValue == first || $0.file == first }) else { continue }
            guard isWhole || Self.panelOfAPart.contains(section) else { continue }
            let path = ([WebsiteLayout.panel] + parts.dropLast().map { WebsiteReadableNames.safe($0, or: "cartella") }).joined(separator: "/")
            let stored = (file.path as NSString).pathExtension, own = (last as NSString).pathExtension.lowercased()
            // What was a page or a program is text now: `header.html.txt`.
            let isSame = own == stored || own.isEmpty
            let ext = isSame || WebsiteReadableNames.safe(own, or: "") != own ? stored : own + "." + stored
            let name = names[path, default: .init()].unique(WebsiteReadableNames.safe((last as NSString).deletingPathExtension, or: "file"), ext: ext)
            try makeFolder(path)
            if try copyPanel(file.path, panel, to: path + "/" + name) {
                files.append(.object(["file": .string(path + "/" + name), "section": .string(section.rawValue), "original": .string(file.original)]))
            }
        }
        _ = try copyPanel("\(WebsiteLayout.panel)/\(WebsitePanel.reenter)", panel, to: "\(WebsiteLayout.panel)/\(WebsitePanel.reenter)")
        try write(WebsiteJSONValue.object([
            "importedAt": .string(panel.importedAt.formatted(.iso8601)), "files": .array(files),
            "sections": try Self.json(panel.sections),
        ]), to: "\(WebsiteLayout.panel)/sections.json")

        for section in panel.sections {
            if section.status != .captured || section.isOld(now: options.now) {
                gaps.add(.panel, "\(section.section.title): \(WebsitePanel.describe(section, now: options.now))"
                    + (section.notes.isEmpty ? "" : " (\(section.notes.map(Self.code).joined(separator: "; ")))"))
            }
            if !isWhole, !Self.panelOfAPart.contains(section.section), section.status != .missing {
                gaps.add(.panel, "\(section.section.title): raccolte, ma non esportate perché riguardano il sito intero")
            }
        }
        for refused in panel.refused { gaps.add(.panel, "\(Self.code(refused.file)): rifiutato all'importazione, \(Self.code(refused.reason))") }
        for unknown in panel.unknown { gaps.add(.panel, "\(Self.code(unknown)): non previsto dal kit, mai importato") }
        if panel.toReenter > 0 { gaps.add(.panel, "Valori riservati tolti: \(panel.toReenter). Dove stavano è in `panel/\(WebsitePanel.reenter)`") }
    }

    private func copyPanel(_ path: String, _ panel: WebsitePanel, to name: String) throws -> Bool {
        do {
            guard let listed = panel.files[path] else { throw WebsiteArchiveError.missingFile(path) }
            try copy.copy(path, to: target.appendingPathComponent(name), as: listed)
            count(listed.size)
            return true
        } catch let error where Self.isAboutTheCopy(error) {
            gaps.add(.panel, "\(Self.code(name)): \(error.localizedDescription)")
            return false
        }
    }
}
