import Foundation
import UniformTypeIdentifiers

/// What the crawler must remember besides the queue, saved with it.
struct WebsiteCrawlState: Codable, Equatable {
    /// `sha256` is nil when the file could not be had. `children` are the addresses in a style sheet.
    struct Asset: Codable, Equatable { var sha256: String?; var children: [String] = [] }

    /// The path this crawl is limited to.
    var only: String?
    var adapter: String?
    var isSeeded = false
    /// The pages of the last copy that nothing links any more were queued too.
    var areKnownPagesQueued = false
    /// Stopped by a limit with pages still to do.
    var isLimited = false
    var bytes: Int64 = 0
    var redirects: [String: WebsiteRedirectList.Redirect] = [:]
    var assets: [String: Asset] = [:]
    /// Page id → id of the first page that links it.
    var foundOn: [String: String] = [:]
    var attempts: [String: Int] = [:]
    var warnings: [String] = []
}

enum WebsiteCrawlError: LocalizedError, Equatable {
    case invalidPath(String), wholeCrawlInProgress, nothingSaved(String)

    var errorDescription: String? {
        switch self {
        case .invalidPath(let path): return "Percorso non valido: «\(path)» (deve iniziare con /)"
        case .wholeCrawlInProgress:
            return "C'è una copia di tutto il sito lasciata a metà: completala, oppure ricomincia da capo"
        case .nothingSaved(let why): return "Nessuna pagina salvata: \(why). La copia precedente resta com'è"
        }
    }
}

struct WebsiteCrawlReport {
    enum Pause: Equatable { case tooManyRequests(until: Date), unreachable(String), cancelled }
    enum Outcome: Equatable {
        case swapped(WebsiteManifest)
        case refusedDrop(previous: Int, found: Int)
        /// A Mac backup was running all the time; the next run only puts the copy in place.
        case postponed
        /// Everything done so far is saved; the next run goes on from here.
        case paused(Pause)
    }

    let outcome: Outcome
    let pages: Int
    let failures: [WebsiteProgress.Failure]
    let warnings: [String]

    var message: String {
        switch outcome {
        case .swapped(let manifest):
            return "\(manifest.complete ? "Copia completa" : "Copia parziale"): \(manifest.pages) pagine, \(manifest.assets) file"
        case .refusedDrop(let previous, let found):
            return "Trovate \(found) pagine invece di \(previous): la copia precedente non è stata sostituita"
        case .postponed: return "Copia pronta: andrà al suo posto quando il backup del Mac sarà finito"
        case .paused(.tooManyRequests(let until)):
            return "Il sito chiede di rallentare: copia sospesa, riprendi più tardi (dalle \(until.formatted(date: .abbreviated, time: .shortened)))"
        case .paused(.unreachable(let why)): return "\(why). Copia sospesa, riprendi più tardi"
        case .paused(.cancelled): return "Copia interrotta: riprenderà da dove era arrivata"
        }
    }
}

/// Copies a public website into its archive: one request at a time, reading only.
///
/// `run` blocks and belongs on a background thread. It holds the lock of the site until it returns.
final class WebsiteCrawler {
    struct Options {
        /// Only the pages under this path; the others stay as in the last copy.
        var only: String?
        /// Page addresses asked in one crawl, answers of any kind included. The default stops a
        /// site that invents links for ever (calendars, filters).
        var maxPages = 20_000
        /// Starts over instead of going on with an interrupted crawl.
        var restart = false
        /// Puts in place a copy refused because it has too few pages.
        var acceptDrop = false
    }

    struct Environment {
        var adapters: [WebsiteAdapter] = []
        var boundary = SafeFetcher.Boundary()
        var limits = SafeFetcher.Limits()
        var gate = WebsiteSwapGate()
        var isCancelled: () -> Bool = { false }
        var version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    static func run(_ site: WebsiteSite, archive: WebsiteArchive, options: Options = Options(),
                    environment: Environment = Environment()) throws -> WebsiteCrawlReport {
        try WebsiteCrawler(site, archive, options, environment).run()
    }

    /// The crawl ends here for now, whatever it was doing.
    private struct Stop: Error { let reason: WebsiteCrawlReport.Pause }
    /// One address could not be had; the crawl goes on.
    private struct Unavailable: Error { let reason: String; var isTransient = false; var isRule = false }

    private enum Fetched {
        case content(SafeFetcher.Response, file: URL, at: WebsiteURL)
        case redirect(to: WebsiteURL, status: Int, isOffsite: Bool)
        case status(Int)
    }

    private static let maxPageBytes: Int64 = 50 << 20
    private static let maxAssetBytes: Int64 = 200 << 20
    /// A longer wait is not worth a process standing still.
    private static let maxWait: TimeInterval = 3600
    private static let maxFailuresInARow = 5
    private static let maxFilesPerPage = 5000
    private static let requestsBetweenSaves = 25

    private let home: WebsiteURL
    private let siteHosts: Set<String>
    private let only: String?
    private let options: Options
    private let environment: Environment
    private let staging: WebsiteStaging
    private let fetcher: SafeFetcher
    private let siteInterval: TimeInterval
    private var adapter: WebsiteAdapter = GenericWebsiteAdapter()
    private var robots: [String: Result<WebsiteRobots, Unavailable>] = [:]
    private var known: Set<String> = []
    private var requestsSinceSave = 0
    private var failuresInARow = 0
    /// Pages given up during the current run of failures: not their fault if the site is down.
    private var recentlyFailed: [WebsiteURL] = []
    private var isProbing = false
    /// What was collected has been thrown away: nothing to save.
    private var isAbandoned = false

    private init(_ site: WebsiteSite, _ archive: WebsiteArchive, _ options: Options, _ environment: Environment) throws {
        guard let home = WebsiteURL(site.url.absoluteString) else { throw WebsiteSiteError.invalidURL(site.url.absoluteString) }
        self.home = home
        self.options = options
        self.environment = environment
        only = try options.only.flatMap(Self.scope)
        let authority = home.authority
        siteHosts = [authority, authority.hasPrefix("www.") ? String(authority.dropFirst(4)) : "www." + authority]
        siteInterval = 1 / min(site.rate, WebsiteSite.maxRate)
        staging = try WebsiteStaging(archive: archive, siteURL: home.absolute, acceptingRefused: options.acceptDrop,
                                     now: environment.boundary.now)
        if options.restart || staging.progress.crawl.only != only {
            // A crawl of one path is soon done again; a whole one may be hours of work.
            guard options.restart || !staging.progress.crawl.isSeeded || staging.progress.crawl.only != nil else {
                throw WebsiteCrawlError.wholeCrawlInProgress
            }
            try staging.restart()
        }
        staging.progress.crawl.only = only
        fetcher = SafeFetcher(hosts: siteHosts, interval: siteInterval, version: environment.version,
                              received: staging.progress.crawl.bytes, limits: environment.limits,
                              boundary: environment.boundary, isCancelled: environment.isCancelled)
        if let name = staging.progress.crawl.adapter {
            if let found = environment.adapters.first(where: { $0.name == name }) { try use(found) }
            else if name != adapter.name { staging.progress.crawl.adapter = nil }
        }
        // Five refusals in a row ended the last run: this one has five of its own.
        if staging.progress.consecutive429 >= WebsiteBackoff.maxInARow { staging.progress.consecutive429 = 0 }
    }

    /// `/blog/` → `/blog`, in the spelling of the addresses. Nil is the whole site.
    private static func scope(_ path: String) throws -> String? {
        guard path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains("#"),
              let url = WebsiteURL("https://example.com" + path), !url.hasQuery else { throw WebsiteCrawlError.invalidPath(path) }
        let trimmed = url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - The crawl

    private func run() throws -> WebsiteCrawlReport {
        do {
            if !staging.progress.readyToSwap { try crawl() }
            return report(try finish())
        } catch let stop as Stop {
            if case .unreachable = stop.reason { forgiveRecentFailures() }
            try save()
            let report = report(.paused(stop.reason))
            Log.info("Website \(staging.archive.siteID): \(report.message)")
            return report
        } catch {
            // What stopped us may also prevent saving (a full disk): the first error is the one to tell.
            if !isAbandoned { try? save() }
            throw error
        }
    }

    private func crawl() throws {
        if !staging.progress.crawl.isSeeded { try seed() }
        // Asked again on every run: the rules may have changed. Not when there is no room for an answer.
        else if !fetcher.isFull { _ = try rules(for: home.authority) }
        known = staging.progress.done.union(staging.progress.queue.compactMap { WebsiteURL($0)?.id })
        while true {
            if environment.isCancelled() { throw Stop(reason: .cancelled) }
            guard let next = staging.progress.queue.first else {
                guard !staging.progress.crawl.areKnownPagesQueued else { return }
                // Nothing leads to them any more, which is not the same as "they are gone": ask.
                staging.progress.crawl.areKnownPagesQueued = true
                for page in staging.currentPages.values.sorted(by: { $0.url < $1.url }) where page.status == .ok {
                    if let url = WebsiteURL(page.url) { enqueue(url, from: nil) }
                }
                continue
            }
            if staging.progress.done.count >= options.maxPages || fetcher.isFull {
                staging.progress.crawl.isLimited = true
                Log.warn("Website \(staging.archive.siteID): limit reached, \(staging.progress.queue.count) addresses not visited")
                return
            }
            staging.progress.crawl.isLimited = false
            guard let url = WebsiteURL(next) else { staging.progress.queue.removeFirst(); continue }
            try autoreleasepool { try visit(url) }
        }
    }

    private func finish() throws -> WebsiteCrawlReport.Outcome {
        let isPartial = only != nil || staging.progress.crawl.isLimited
        var redirects = staging.progress.crawl.redirects
        if isPartial {
            try carryUnvisited()
            let file = staging.archive.current.appendingPathComponent("site/redirects.json")
            for old in WebsiteJSON.read(WebsiteRedirectList.self, file)?.redirects ?? [] where redirects[old.from] == nil {
                redirects[old.from] = old
            }
        }
        try staging.write(WebsiteJSON.encode(WebsiteRedirectList(redirects: redirects.values.sorted { $0.from < $1.from })),
                          to: "site/redirects.json")
        do {
            // A partial crawl on top of a complete copy leaves it complete: the rest was carried over.
            let complete = !isPartial || staging.archive.currentManifest()?.complete == true
            switch try staging.finish(adapter: adapter.name, toolVersion: environment.version, complete: complete,
                                      acceptDrop: options.acceptDrop, gate: environment.gate) {
            case .swapped(let manifest): return .swapped(manifest)
            case .refusedDrop(let previous, let found): return .refusedDrop(previous: previous, found: found)
            case .postponed: return .postponed
            }
        } catch let error as WebsiteArchiveError {
            if case .system = error { throw error }
            // Going on from here would fail in the same way for ever.
            let why = staging.progress.failures.first?.reason
            try staging.restart()
            isAbandoned = true
            if error == .noPages, let why { throw WebsiteCrawlError.nothingSaved(why) }
            throw error
        }
    }

    /// Outside the path, or beyond the limit: as in the last copy.
    private func carryUnvisited() throws {
        for old in staging.currentPages.values where !staging.progress.done.contains(old.id) {
            if old.status == .ok { try staging.carryPage(old.id) }
            else if old.status != .removed { staging.progress.pages[old.id] = old }
        }
        for path in staging.archive.currentManifest()?.files.keys.sorted() ?? [] where path.hasPrefix("site/") {
            _ = try staging.carry(path)
        }
    }

    private func report(_ outcome: WebsiteCrawlReport.Outcome) -> WebsiteCrawlReport {
        WebsiteCrawlReport(outcome: outcome, pages: staging.progress.pages.values.filter { $0.status == .ok }.count,
                           failures: staging.progress.failures, warnings: staging.progress.crawl.warnings)
    }

    // MARK: - Where to start

    private func seed() throws {
        staging.progress.queue = []
        known = staging.progress.done
        let rules = try rules(for: home.authority)
        // The home page first, always: it tells the platform and leads everywhere.
        enqueue(home, from: nil, anywhere: true)
        if let only, let url = home.resolve(only) { enqueue(url, from: nil) }
        let standard = home.resolve("/sitemap.xml")!
        var queue = rules.sitemaps.compactMap(home.resolve) + [standard]
        var seen: Set<WebsiteURL> = []
        while !queue.isEmpty, seen.count < 1000 {
            let url = queue.removeFirst().secured
            guard seen.insert(url).inserted else { continue }
            guard let sitemap = try readSitemap(url, isExpected: url != standard) else { continue }
            queue += sitemap.sitemaps.compactMap(url.resolve)
            for page in sitemap.pages { if let page = url.resolve(page) { enqueue(page, from: nil) } }
        }
        staging.progress.crawl.isSeeded = true
        try save()
    }

    private func readSitemap(_ url: WebsiteURL, isExpected: Bool) throws -> WebsiteSitemap? {
        let path = WebsiteLayout.sitemap(url)
        do {
            guard siteHosts.contains(url.authority) else { throw Unavailable(reason: "fuori dal sito") }
            switch try follow(url, within: siteHosts, maxBytes: Self.maxPageBytes) {
            case .content(let response, let file, _):
                defer { try? FileManager.default.removeItem(at: file) }
                let data = try Data(contentsOf: file)
                guard !isHTML(response, data) else { throw Unavailable(reason: "non è una mappa del sito") }
                try staging.write(data, to: path)
                let sitemap = WebsiteSitemap(data)
                if sitemap.isDamaged { warn("Mappa del sito danneggiata: \(url.absolute)") }
                return sitemap
            case .status(let code): throw Unavailable(reason: "risposta \(code)")
            case .redirect: throw Unavailable(reason: "rinvio fuori dal sito")
            }
        } catch let error as Unavailable {
            if isExpected || error.isTransient { warn("Mappa del sito non letta: \(url.absolute) (\(error.reason))") }
            if error.isTransient { _ = try staging.carry(path) }
            return nil
        }
    }

    private func enqueue(_ address: WebsiteURL, from page: String?, anywhere: Bool = false) {
        let url = address.secured
        guard siteHosts.contains(url.authority), !SafeFetcher.isForbidden(url), anywhere || isInScope(url),
              known.insert(url.id).inserted else { return }
        staging.progress.queue.append(url.absolute)
        if let page { staging.progress.crawl.foundOn[url.id] = page }
    }

    private func isInScope(_ url: WebsiteURL) -> Bool {
        guard let only else { return true }
        return url.path == only || url.path.hasPrefix(only + "/")
    }

    // MARK: - One page

    /// The page stays first in the queue until it is complete with its files.
    private func visit(_ url: WebsiteURL) throws {
        do {
            switch try follow(url, within: siteHosts, maxBytes: Self.maxPageBytes, stopAt: { $0.id != url.id }) {
            case .status(let code):
                try record(url, code == 404 || code == 410 ? .notFound : .error)
                if code != 404, code != 410 { fail(url, "risposta \(code)") }
            case .redirect(let target, let status, let isOffsite):
                staging.progress.crawl.redirects[url.absolute] = .init(from: url.absolute, to: target.absolute, status: status)
                try record(url, isOffsite ? .offsite : .redirect)
                if !isOffsite { enqueue(target, from: staging.progress.crawl.foundOn[url.id]) }
            case .content(let response, let file, let final):
                defer { try? FileManager.default.removeItem(at: file) }
                let data = try Data(contentsOf: file)
                if isHTML(response, data) { try savePage(url, at: final, data, response.contentType) }
                else { try saveLinkedFile(url, file, response.contentType) }
            }
        } catch let error as Unavailable {
            // Left in the queue: the main loop sees the limit and stops there.
            if fetcher.isFull { return }
            let attempts = staging.progress.crawl.attempts[url.id, default: 0] + 1
            staging.progress.crawl.attempts[url.id] = attempts
            if error.isTransient, attempts < 2 {
                staging.progress.queue.removeFirst()
                staging.progress.queue.append(url.absolute)
                return
            }
            fail(url, error.reason)
            if !error.isRule { try record(url, .error) }
            if error.isTransient { recentlyFailed.append(url) }
        }
        staging.progress.queue.removeFirst()
        // The home page is only looked at when it is outside the path asked for.
        if isInScope(url) { staging.progress.done.insert(url.id) }
        try saveNowAndThen()
    }

    private func record(_ url: WebsiteURL, _ status: WebsitePage.Status, title: String = "") throws {
        guard isInScope(url), var page = WebsitePage(url: url.absolute, status: status) else { return }
        page.slug = WebsitePageDetails.slug(url)
        page.title = title
        try staging.record(page)
    }

    private func savePage(_ url: WebsiteURL, at final: WebsiteURL, _ data: Data, _ contentType: String) throws {
        var html = WebsiteHTML(data, contentType: contentType)
        if staging.progress.crawl.adapter == nil {
            let found = environment.adapters.first { $0.recognises(html, page: final) } ?? GenericWebsiteAdapter()
            try use(found)
            staging.progress.crawl.adapter = found.name
        }
        guard isInScope(url) else {
            let references = WebsiteReferences(html, base: final)
            for link in references.links + references.frames { enqueue(link, from: nil) }
            return
        }

        let raw = WebsiteLayout.page(url.id, WebsiteLayout.rawHTML)
        // An unchanged page keeps its old bytes: everything else is derived from what is kept.
        if try staging.write(data, to: raw) == .kept { html = WebsiteHTML(try staging.read(raw), contentType: contentType) }
        let references = WebsiteReferences(html, base: final)
        var details = WebsitePageDetails(url: final, html: html, references: references)
        let extras = try fetchExtras(of: final, id: url.id, warnings: &details.warnings)

        var embeds: Set<String> = []
        let pages = references.frames.filter { siteHosts.contains($0.secured.authority) }
        for frame in references.frames where !siteHosts.contains(frame.secured.authority) { embeds.insert(frame.absolute) }
        let files = references.links.map(\.secured).filter { siteHosts.contains($0.authority) && Self.isFile($0) }
        let saved = try saveAssets(references.resources.map(\.secured), files: files, page: url.id, embeds: &embeds)
        details.embeds = embeds.sorted()
        details.assets = saved.sorted { $0.key < $1.key }.map { .init(url: $0.key, sha256: $0.value) }
        adapter.normalize(&details, html: html, extras: extras)
        try staging.write(WebsiteJSON.encode(details), to: WebsiteLayout.page(url.id, "page.json"))
        // The address that answered: the same whichever spelling was met first.
        try record(final, .ok, title: details.title)
        for link in references.links + pages where !Self.isFile(link) { enqueue(link, from: url.id) }
    }

    private func fetchExtras(of page: WebsiteURL, id: String, warnings: inout [String]) throws -> [String: Data] {
        var extras: [String: Data] = [:]
        for (name, url) in adapter.extraFiles(for: page).sorted(by: { $0.key < $1.key }) {
            let path = WebsiteLayout.page(id, name)
            do {
                guard case .content(_, let file, _) = try follow(url, within: siteHosts, maxBytes: Self.maxPageBytes) else {
                    throw Unavailable(reason: "risposta inattesa")
                }
                defer { try? FileManager.default.removeItem(at: file) }
                try staging.write(Data(contentsOf: file), to: path)
            } catch let error as Unavailable {
                fail(url, error.reason)
                guard try staging.carry(path) else {
                    warnings.append("\(name) non disponibile")
                    continue
                }
            }
            let data = try staging.read(path)
            if name.hasSuffix(".json.txt"), (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) == nil {
                warnings.append("\(name) non è JSON valido")
            }
            extras[name] = data
        }
        return extras
    }

    /// A link that looked like a page and is a document.
    private func saveLinkedFile(_ url: WebsiteURL, _ file: URL, _ contentType: String) throws {
        let page = staging.progress.crawl.foundOn[url.id] ?? home.id
        let asset = try staging.storeAsset(fileAt: file, url: url.absolute, contentType: Self.mediaType(contentType),
                                           ext: Self.fileExtension(url, contentType), use: .init(page: page))
        staging.progress.crawl.assets[url.absolute] = .init(sha256: asset.sha256)
    }

    // MARK: - Files

    /// Downloads what a page uses, and what its style sheets use. Returns address → hash.
    private func saveAssets(_ resources: [WebsiteURL], files: [WebsiteURL], page: String,
                            embeds: inout Set<String>) throws -> [String: String?] {
        var result: [String: String?] = [:]
        var queue = resources + files
        let linked = Set(files)
        var next = 0
        while next < queue.count {
            let url = queue[next]
            next += 1
            // Style sheets can import each other without end.
            guard result.count < Self.maxFilesPerPage else {
                warn("Più di \(Self.maxFilesPerPage) file in una pagina: \(page)")
                break
            }
            guard !result.keys.contains(url.absolute), !embeds.contains(url.absolute), !SafeFetcher.isForbidden(url) else { continue }
            guard siteHosts.union(adapter.assetHosts).contains(url.authority) else {
                embeds.insert(url.absolute)
                continue
            }
            let asset = try staging.progress.crawl.assets[url.absolute] ?? download(url, page: page, isLink: linked.contains(url))
            staging.progress.crawl.assets[url.absolute] = asset
            let use = WebsiteAsset.Use(page: page)
            if let sha256 = asset.sha256 {
                if staging.progress.assets[sha256]?.uses.contains(use) == false { staging.progress.assets[sha256]?.add(urls: [], uses: [use]) }
                result[url.absolute] = .some(sha256)
            } else {
                result[url.absolute] = .some(try staging.carryAsset(url: url.absolute, use: use)?.sha256)
            }
            queue += asset.children.compactMap { WebsiteURL($0) }
            try saveNowAndThen()
        }
        return result
    }

    private func download(_ url: WebsiteURL, page: String, isLink: Bool) throws -> WebsiteCrawlState.Asset {
        do {
            let fetched: Fetched
            do { fetched = try follow(url, within: fetcher.hosts, maxBytes: Self.maxAssetBytes) }
            catch let error as Unavailable where error.isTransient {
                fetched = try follow(url, within: fetcher.hosts, maxBytes: Self.maxAssetBytes)
            }
            switch fetched {
            case .status(let code): throw Unavailable(reason: "risposta \(code)")
            case .redirect(let target, _, _): throw Unavailable(reason: "rinvio a \(target.absolute)")
            case .content(let response, let file, let final):
                defer { try? FileManager.default.removeItem(at: file) }
                let start = try Self.start(of: file)
                if isHTML(response, start) {
                    // `/minutes.pdf` may be a page about the PDF.
                    guard isLink else { throw Unavailable(reason: "una pagina al posto di un file") }
                    enqueue(url, from: page)
                    return .init(sha256: nil)
                }
                let ext = Self.fileExtension(final, response.contentType)
                let asset = try staging.storeAsset(fileAt: file, url: url.absolute, contentType: Self.mediaType(response.contentType),
                                                   ext: ext, use: .init(page: page))
                guard asset.ext == "css", asset.size <= Self.maxPageBytes else { return .init(sha256: asset.sha256) }
                let css = String(decoding: try staging.read(asset.path), as: UTF8.self)
                let children = WebsiteReferences.addresses(inCSS: css).compactMap(final.resolve).map(\.secured.absolute)
                return .init(sha256: asset.sha256, children: children)
            }
        } catch let error as Unavailable {
            fail(url, error.reason)
            return .init(sha256: nil)
        }
    }

    private static func start(of file: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try handle.read(upToCount: 512) ?? Data()
    }

    private static func mediaType(_ contentType: String) -> String {
        contentType.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private func isHTML(_ response: SafeFetcher.Response, _ data: Data) -> Bool {
        let type = Self.mediaType(response.contentType)
        if !type.isEmpty { return type == "text/html" || type == "application/xhtml+xml" }
        let start = String(decoding: data.prefix(512), as: UTF8.self).lowercased()
        return start.contains("<!doctype html") || start.contains("<html")
    }

    private static func pathExtension(_ url: WebsiteURL) -> String {
        (WebsitePageDetails.slug(url) as NSString).pathExtension.lowercased()
    }

    private static func isFile(_ url: WebsiteURL) -> Bool { WebsiteLayout.assetExtensions.contains(pathExtension(url)) }

    /// The name is trusted when it is one we keep; otherwise the type declared by the server.
    private static func fileExtension(_ url: WebsiteURL, _ contentType: String) -> String {
        let type = mediaType(contentType)
        if type == "text/css" { return "css" }
        if type.contains("javascript") { return "bin" }
        if isFile(url) { return pathExtension(url) }
        return UTType(mimeType: type)?.preferredFilenameExtension ?? "bin"
    }

    // MARK: - Asking

    /// Follows redirects one hop at a time inside `hosts`; every hop is a request like any other.
    private func follow(_ start: WebsiteURL, within hosts: Set<String>, maxBytes: Int64, ignoringRules: Bool = false,
                        stopAt: (WebsiteURL) -> Bool = { _ in false }) throws -> Fetched {
        var url = start
        for _ in 0..<10 {
            if !ignoringRules, try !rules(for: url.authority).allows(url) {
                throw Unavailable(reason: "robots.txt chiede di non leggerlo", isRule: true)
            }
            let file = staging.partialFile()
            var isKept = false
            defer { if !isKept { try? FileManager.default.removeItem(at: file) } }
            let response = try request(url, to: file, maxBytes: maxBytes)
            switch response.status {
            case 200..<300:
                isKept = true
                return .content(response, file: file, at: url)
            case 300..<400:
                guard let target = response.location.flatMap(url.resolve) else { throw Unavailable(reason: "rinvio non valido") }
                let next = target.secured
                guard hosts.contains(next.authority) else { return .redirect(to: target, status: response.status, isOffsite: true) }
                if SafeFetcher.isForbidden(next) || stopAt(next) { return .redirect(to: next, status: response.status, isOffsite: false) }
                url = next
            default: return .status(response.status)
            }
        }
        throw Unavailable(reason: "troppi rinvii")
    }

    /// robots.txt of a host, read once per run. The two spellings of the site share one.
    private func rules(for authority: String) throws -> WebsiteRobots {
        let isSite = siteHosts.contains(authority)
        let host = isSite ? home.authority : authority
        if let known = robots[host] { return try known.get() }
        func read() throws -> WebsiteRobots {
            let url = WebsiteURL("https://\(host)/robots.txt")!
            let fetched = try follow(url, within: isSite ? siteHosts : [host], maxBytes: 5 << 20, ignoringRules: true)
            guard case .content(let response, let file, _) = fetched else { return WebsiteRobots() }
            defer { try? FileManager.default.removeItem(at: file) }
            let data = try Data(contentsOf: file)
            guard !isHTML(response, data) else { return WebsiteRobots() }
            if isSite { try staging.write(data, to: "site/robots.txt.txt") }
            return WebsiteRobots(data)
        }
        do {
            let rules: WebsiteRobots
            do { rules = try read() } catch let error as Unavailable where error.isTransient { rules = try read() }
            robots[host] = .success(rules)
            fetcher.interval = max(fetcher.interval, rules.crawlDelay)
            return rules
        } catch let error as Unavailable {
            // Rules that cannot be read are not permission.
            if isSite { throw Stop(reason: .unreachable(error.reason)) }
            robots[host] = .failure(Unavailable(reason: error.reason))
            throw Unavailable(reason: error.reason)
        }
    }

    /// One answer, however long the server makes us wait for it.
    private func request(_ url: WebsiteURL, to file: URL?, maxBytes: Int64) throws -> SafeFetcher.Response {
        while true {
            try waitIfAsked()
            let response: SafeFetcher.Response
            do {
                response = try fetcher.fetch(url, to: file, maxBytes: maxBytes)
            } catch SafeFetcher.Failure.cancelled {
                throw Stop(reason: .cancelled)
            } catch let error as SafeFetcher.Failure {
                requestsSinceSave += 1
                switch error {
                case .timedOut, .unreachable: throw try serverTrouble(error.localizedDescription)
                default: throw Unavailable(reason: error.localizedDescription)
                }
            }
            requestsSinceSave += 1
            if response.status == 429 || (response.status == 503 && response.retryAfter != nil) {
                try slowDown(response.retryAfter)
                continue
            }
            staging.progress.consecutive429 = 0
            guard response.status < 500 else { throw try serverTrouble("Risposta \(response.status) dal sito") }
            failuresInARow = 0
            recentlyFailed = []
            return response
        }
    }

    private func waitIfAsked() throws {
        guard let until = staging.progress.retryAt else { return }
        let wait = until.timeIntervalSince(environment.boundary.now())
        guard wait <= Self.maxWait else { throw Stop(reason: .tooManyRequests(until: until)) }
        do { try fetcher.pause(wait) } catch SafeFetcher.Failure.cancelled { throw Stop(reason: .cancelled) }
        staging.progress.retryAt = nil
    }

    private func slowDown(_ retryAfter: String?) throws {
        staging.progress.consecutive429 += 1
        let count = staging.progress.consecutive429
        let now = environment.boundary.now()
        let until = now.addingTimeInterval(WebsiteBackoff.wait(retryAfter: retryAfter, inARow: count, now: now))
        staging.progress.retryAt = until
        try save()
        guard count < WebsiteBackoff.maxInARow else { throw Stop(reason: .tooManyRequests(until: until)) }
    }

    /// Several failures in a row: if the home page does not answer either, the site is down and
    /// insisting would only make it worse. If it does, those addresses are broken on their own.
    private func serverTrouble(_ reason: String) throws -> Unavailable {
        failuresInARow += 1
        if failuresInARow >= Self.maxFailuresInARow, !isProbing {
            isProbing = true
            defer { isProbing = false }
            do { _ = try request(home, to: nil, maxBytes: Self.maxPageBytes) }
            catch is Unavailable { throw Stop(reason: .unreachable(reason)) }
        }
        return Unavailable(reason: reason, isTransient: true)
    }

    // MARK: - Bookkeeping

    private func use(_ adapter: WebsiteAdapter) throws {
        self.adapter = adapter
        fetcher.hosts = siteHosts.union(adapter.assetHosts)
        staging.fingerprint = try WebsiteFingerprint(adding: adapter.volatilePatterns)
    }

    private func fail(_ url: WebsiteURL, _ reason: String) {
        staging.progress.failures.removeAll { $0.url == url.absolute }
        staging.progress.failures.append(.init(url: url.absolute, reason: reason))
    }

    private func warn(_ text: String) {
        if !staging.progress.crawl.warnings.contains(text) { staging.progress.crawl.warnings.append(text) }
    }

    private func forgiveRecentFailures() {
        staging.progress.crawl.attempts = [:]
        for url in recentlyFailed {
            staging.progress.failures.removeAll { $0.url == url.absolute }
            staging.progress.done.remove(url.id)
            staging.progress.pages[url.id] = nil
            staging.progress.queue.append(url.absolute)
        }
    }

    private func saveNowAndThen() throws { if requestsSinceSave >= Self.requestsBetweenSaves { try save() } }

    private func save() throws {
        staging.progress.crawl.bytes = fetcher.received
        requestsSinceSave = 0
        try staging.saveProgress()
    }
}
