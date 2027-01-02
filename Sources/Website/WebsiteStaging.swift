import Darwin
import Foundation

/// Everything an interrupted crawl needs to go on. Saved whole and atomically.
struct WebsiteProgress: Codable, Equatable {
    struct Failure: Codable, Equatable { var url: String; var reason: String }
    struct Drop: Codable, Equatable { var previous: Int; var found: Int }

    var version = 1
    var siteID: String
    var siteURL: String
    var generation = UUID().uuidString
    var startedAt: Date
    var queue: [String] = []
    /// Page ids: every spelling of an address is one page.
    var done: Set<String> = []
    var failures: [Failure] = []
    var consecutive429 = 0
    var retryAt: Date?
    var pages: [String: WebsitePage] = [:]
    var assets: [String: WebsiteAsset] = [:]
    var known: [String: WebsiteManifest.Known] = [:]
    /// The crawl is over; only the exchange is missing (a Mac backup was running).
    var readyToSwap = false
    /// Too few pages: kept for inspection, replaced by the next crawl unless accepted.
    var refusedDrop: Drop?
    var crawl = WebsiteCrawlState()
}

/// One crawl being written. `current/` is only read until the final exchange.
///
/// Files that did not change are hard links to `current/`, so a file here is never opened for
/// writing: it is always replaced by a new one. Used by one thread at a time.
final class WebsiteStaging {
    enum Change { case kept, written }
    enum Outcome: Equatable {
        case swapped(WebsiteManifest)
        /// More than 5% fewer pages than the last complete copy.
        case refusedDrop(previous: Int, found: Int)
        /// A Mac backup was running all the time; the next call completes it.
        case postponed
    }

    let archive: WebsiteArchive
    var progress: WebsiteProgress
    /// The crawler sets it once it knows the platform of the site.
    var fingerprint: WebsiteFingerprint
    private let now: () -> Date
    private let lock: Int32
    private var isFinished = false
    private let currentManifest: WebsiteManifest?
    let currentPages: [String: WebsitePage]
    private let currentAssets: [String: WebsiteAsset]

    /// Continues the interrupted crawl, if there is one. A refused one starts over, unless the
    /// user is accepting it.
    init(archive: WebsiteArchive, siteURL: String, fingerprint: WebsiteFingerprint = .standard,
         acceptingRefused: Bool = false, now: @escaping () -> Date = { Date() }) throws {
        guard WebsiteURL(siteURL)?.id == archive.siteID else { throw WebsiteArchiveError.invalidSiteID(archive.siteID) }
        lock = try archive.lock()
        do {
            try archive.recover()
            if let saved = archive.savedProgress(), saved.version == 1, saved.siteID == archive.siteID, saved.refusedDrop == nil || acceptingRefused {
                progress = saved
            } else {
                if FileManager.default.fileExists(atPath: archive.staging.path) {
                    try FileManager.default.removeItem(at: archive.staging)
                }
                progress = WebsiteProgress(siteID: archive.siteID, siteURL: siteURL, startedAt: now())
            }
        } catch {
            close(lock)
            throw error
        }
        self.archive = archive
        self.fingerprint = fingerprint
        self.now = now
        currentManifest = archive.currentManifest()
        let pages = WebsiteJSON.read(WebsiteIndex.self, archive.current.appendingPathComponent(WebsiteLayout.index))?.pages ?? []
        currentPages = Dictionary(pages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let assets = WebsiteJSON.read(WebsiteAssetList.self, archive.current.appendingPathComponent(WebsiteLayout.assets))?.assets ?? []
        currentAssets = Dictionary(assets.map { ($0.sha256, $0) }, uniquingKeysWith: { first, _ in first })
        try saveProgress()
    }

    /// Throws away what was collected. A server that asked to wait is still owed the wait.
    func restart() throws {
        guard !isFinished else { throw WebsiteArchiveError.finished }
        if FileManager.default.fileExists(atPath: archive.staging.path) { try FileManager.default.removeItem(at: archive.staging) }
        var fresh = WebsiteProgress(siteID: archive.siteID, siteURL: progress.siteURL, startedAt: now())
        fresh.consecutive429 = progress.consecutive429
        fresh.retryAt = progress.retryAt
        progress = fresh
        try saveProgress()
    }

    deinit { if !isFinished { close(lock) } }

    // MARK: - Writing

    func saveProgress() throws {
        guard !isFinished else { throw WebsiteArchiveError.finished }
        try replace(WebsiteLayout.progress, with: WebsiteJSON.encode(progress))
    }

    /// Saves a file, or keeps the one of the last copy (bytes and date) when nothing but
    /// volatile values changed. On `.kept`, derive other files from `read(_:)`, not from `data`.
    @discardableResult
    func write(_ data: Data, to path: String) throws -> Change {
        guard !isFinished else { throw WebsiteArchiveError.finished }
        guard WebsiteLayout.isAllowed(path), path != WebsiteLayout.manifest, !path.hasPrefix("removed/"),
              !path.hasPrefix("assets/"), !WebsiteLayout.isPanel(path) else { throw WebsiteArchiveError.invalidPath(path) }
        let value = fingerprint.value(data, path: path)
        for (folder, isCurrent) in [(archive.current, true), (archive.staging, false)] {
            let file = folder.appendingPathComponent(path)
            guard WebsiteTree.regularFileSize(file.path) != nil, let old = try? Data(contentsOf: file),
                  fingerprint.value(old, path: path) == value else { continue }
            if isCurrent { try link(file.path, as: path) }
            return .kept
        }
        try replace(path, with: data)
        return .written
    }

    /// For a file that no longer matches what it came from.
    func discard(_ path: String) throws {
        guard !isFinished else { throw WebsiteArchiveError.finished }
        guard WebsiteLayout.isAllowed(path) else { throw WebsiteArchiveError.invalidPath(path) }
        if unlink(archive.staging.appendingPathComponent(path).path) != 0, errno != ENOENT { throw WebsiteArchiveError.system("unlink", errno) }
    }

    func read(_ path: String) throws -> Data {
        guard WebsiteLayout.isAllowed(path) else { throw WebsiteArchiveError.invalidPath(path) }
        return try Data(contentsOf: archive.staging.appendingPathComponent(path))
    }

    /// Where to download a file before `storeAsset(fileAt:)`.
    func partialFile() -> URL { archive.partial.appendingPathComponent(UUID().uuidString) }

    /// Moves a downloaded file into the store under its content hash; the same content is stored once,
    /// whatever its addresses and names.
    @discardableResult
    func storeAsset(fileAt file: URL, url: String, contentType: String, ext: String,
                    use: WebsiteAsset.Use?) throws -> WebsiteAsset {
        guard !isFinished else { throw WebsiteArchiveError.finished }
        guard let size = WebsiteTree.regularFileSize(file.path) else { throw WebsiteArchiveError.missingFile(file.lastPathComponent) }
        let sha256 = try WebsiteHash.hex(fileAt: file.path)
        let known = progress.assets[sha256] ?? currentAssets[sha256]
        var asset = progress.assets[sha256] ?? WebsiteAsset(
            sha256: sha256, ext: known?.ext ?? WebsiteLayout.safeExtension(ext), size: size,
            contentType: known?.contentType ?? contentType, urls: [], uses: [])
        asset.add(urls: [url], uses: use.map { [$0] } ?? [])
        if try !carry(asset.path) {
            let target = archive.staging.appendingPathComponent(asset.path)
            try makeParent(of: target)
            guard rename(file.path, target.path) == 0 else { throw WebsiteArchiveError.system("rename", errno) }
        } else {
            try FileManager.default.removeItem(at: file)
        }
        progress.assets[sha256] = asset
        return asset
    }

    @discardableResult
    func storeAsset(_ data: Data, url: String, contentType: String, ext: String, use: WebsiteAsset.Use?) throws -> WebsiteAsset {
        let file = partialFile()
        try data.write(to: file)
        return try storeAsset(fileAt: file, url: url, contentType: contentType, ext: ext, use: use)
    }

    func record(_ page: WebsitePage) throws {
        guard WebsiteURL(page.url)?.id == page.id, page.status != .removed else { throw WebsiteArchiveError.invalidPage(page.url) }
        progress.pages[page.id] = page
    }

    // MARK: - Carrying over

    /// Reuses a file of the last copy without downloading it. False when there is none or it no
    /// longer matches its manifest: a damaged file must be fetched again, not passed on.
    func carry(_ path: String) throws -> Bool {
        guard WebsiteLayout.isAllowed(path) else { throw WebsiteArchiveError.invalidPath(path) }
        if WebsiteTree.regularFileSize(archive.staging.appendingPathComponent(path).path) != nil { return true }
        guard try isIntact(path) else { return false }
        try link(archive.current.appendingPathComponent(path).path, as: path)
        return true
    }

    private func isIntact(_ path: String) throws -> Bool {
        let source = archive.current.appendingPathComponent(path).path
        guard let expected = currentManifest?.files[path], WebsiteTree.regularFileSize(source) == expected.size else { return false }
        return try WebsiteHash.hex(fileAt: source) == expected.sha256
    }

    /// The version of this address in the last copy, if its file can be reused as it is.
    func known(_ url: String) throws -> WebsiteManifest.Known? {
        guard let known = currentManifest?.known?[url], WebsiteLayout.isAllowed(known.path), try isIntact(known.path) else { return nil }
        return known
    }

    func readCurrent(_ path: String) throws -> Data {
        guard WebsiteLayout.isAllowed(path) else { throw WebsiteArchiveError.invalidPath(path) }
        return try Data(contentsOf: archive.current.appendingPathComponent(path))
    }

    /// The staged file is the very file of the last copy.
    func isCarried(_ path: String) -> Bool {
        var old = stat(), new = stat()
        return lstat(archive.current.appendingPathComponent(path).path, &old) == 0
            && lstat(archive.staging.appendingPathComponent(path).path, &new) == 0 && old.st_ino == new.st_ino
    }

    /// Reuses a file the server says has not changed.
    func reuseAsset(at path: String, url: String, use: WebsiteAsset.Use) throws -> WebsiteAsset? {
        guard let name = path.split(separator: "/").last, let old = currentAssets[String(name.prefix(64))], old.path == path, try carry(path) else { return nil }
        var asset = progress.assets[old.sha256] ?? old
        if progress.assets[old.sha256] == nil { (asset.urls, asset.uses) = ([], []) }
        asset.add(urls: [url], uses: [use])
        progress.assets[old.sha256] = asset
        return asset
    }

    /// Reuses a whole page of the last copy: files, index entry and the assets it uses.
    @discardableResult
    func carryPage(_ id: String) throws -> Bool {
        guard let page = currentPages[id], page.status == .ok,
              try carry(WebsiteLayout.page(id, WebsiteLayout.rawHTML)) else { return false }
        for file in WebsiteLayout.pageFiles { _ = try carry(WebsiteLayout.page(id, file)) }
        for old in currentAssets.values {
            let uses = old.uses.filter { $0.page == id }
            guard !uses.isEmpty else { continue }
            if try carry(old.path) { merge(old, uses: uses, into: &progress.assets) }
            else { Log.error("Website \(archive.siteID): \(old.path), used by page \(id), is damaged or missing") }
        }
        progress.pages[id] = page
        return true
    }

    /// Reuses the file that this address gave last time: the page still shows it, the server no longer has it.
    func carryAsset(url: String, use: WebsiteAsset.Use) throws -> WebsiteAsset? {
        guard let old = currentAssets.values.first(where: { $0.urls.contains(url) }), try carry(old.path) else { return nil }
        merge(old, uses: [use], into: &progress.assets)
        return progress.assets[old.sha256]
    }

    // MARK: - Finishing

    /// Not reached this time (an error, a page limit) is not "gone from the site".
    func carryUnreached() throws {
        for url in progress.failures.map(\.url) + progress.queue {
            if let id = WebsiteURL(url)?.id, progress.pages[id]?.status != .ok { try carryPage(id) }
        }
    }

    /// More than 5% fewer pages than the last complete copy.
    var drop: WebsiteProgress.Drop? {
        let found = progress.pages.values.filter { $0.status == .ok }.count
        let previous = max(currentPages.values.filter { $0.status == .ok }.count, currentManifest?.pages ?? 0)
        return (previous - found) * 100 > previous * 5 ? .init(previous: previous, found: found) : nil
    }

    /// Checks the crawl and puts it in place of the last copy. Whatever goes wrong, `current/`
    /// stays as it was and the crawl can be finished later: this can be called again.
    /// `isUpdate`: only a part of the site was asked, the rest comes from the last copy.
    func finish(adapter: String, toolVersion: String, complete: Bool = true, isUpdate: Bool = false, acceptDrop: Bool = false,
                robots: WebsiteManifest.Robots? = nil, gate: WebsiteSwapGate = WebsiteSwapGate()) throws -> Outcome {
        guard !isFinished else { throw WebsiteArchiveError.finished }
        try carryUnreached()
        let found = progress.pages.values.filter { $0.status == .ok }.count
        guard found > 0 else { throw WebsiteArchiveError.noPages }
        if let drop, !acceptDrop {
            progress.refusedDrop = drop
            try saveProgress()
            Log.warn("Website \(archive.siteID): \(drop.found) pages instead of \(drop.previous), copy not replaced")
            return .refusedDrop(previous: drop.previous, found: drop.found)
        }
        progress.refusedDrop = nil

        let manifest = try prepare(adapter: adapter, toolVersion: toolVersion, complete: complete, isUpdate: isUpdate, robots: robots)
        progress.readyToSwap = true
        try saveProgress()
        var waited: TimeInterval = 0
        while gate.backupIsRunning() {
            guard waited < gate.limit, !gate.isCancelled() else { return .postponed }
            gate.wait(gate.interval)
            waited += gate.interval
        }
        try archive.exchange(using: gate.rename)
        isFinished = true
        close(lock)
        return .swapped(manifest)
    }

    private func prepare(adapter: String, toolVersion: String, complete: Bool, isUpdate: Bool,
                         robots: WebsiteManifest.Robots?) throws -> WebsiteManifest {
        var pages = progress.pages
        var assets = progress.assets
        try keepRemovedPages(pages: &pages, assets: &assets)
        try dropUnlisted(pages: pages, assets: assets)
        try carryPanel()
        try write(WebsiteJSON.encode(WebsiteIndex(pages: pages.values.sorted { ($0.url, $0.id) < ($1.url, $1.id) })),
                  to: WebsiteLayout.index)
        try write(WebsiteJSON.encode(WebsiteAssetList(assets: assets.values.sorted { $0.sha256 < $1.sha256 })),
                  to: WebsiteLayout.assets)

        let files = try WebsiteTree.files(in: archive.staging)
        for page in pages.values where page.status == .ok {
            let path = WebsiteLayout.page(page.id, WebsiteLayout.rawHTML)
            guard files[path] != nil else { throw WebsiteArchiveError.missingFile(path) }
        }
        for asset in assets.values {
            guard let file = files[asset.path] else { throw WebsiteArchiveError.missingFile(asset.path) }
            guard file.sha256 == asset.sha256, file.size == asset.size else { throw WebsiteArchiveError.damagedAsset(asset.path) }
        }
        // A version stays true as long as its file is the same, even if this crawl did not ask for it.
        let old = (currentManifest?.known ?? [:]).filter { files[$0.value.path] == currentManifest?.files[$0.value.path] }
        let known = progress.known.merging(old) { new, _ in new }.filter { files[$0.value.path] != nil }
        let finishedAt = now()
        let manifest = WebsiteManifest(
            siteID: archive.siteID, siteURL: progress.siteURL, generation: progress.generation,
            startedAt: progress.startedAt, finishedAt: finishedAt, adapter: adapter, toolVersion: toolVersion, complete: complete,
            pages: pages.values.filter { $0.status == .ok }.count,
            removedPages: pages.values.filter { $0.status == .removed }.count, assets: assets.count, robots: robots, files: files,
            known: known.isEmpty ? nil : known,
            wholeCrawlAt: !complete ? nil : isUpdate ? currentManifest?.wholeCrawlAt : finishedAt,
            warnings: progress.crawl.warnings.isEmpty ? nil : progress.crawl.warnings,
            failures: progress.failures.isEmpty ? nil : progress.failures)
        try replace(WebsiteLayout.manifest, with: WebsiteJSON.encode(manifest))
        return manifest
    }

    /// Pages no longer on the site stay in the archive, dated, with the images they used.
    private func keepRemovedPages(pages: inout [String: WebsitePage], assets: inout [String: WebsiteAsset]) throws {
        let removed = archive.staging.appendingPathComponent("removed")
        if FileManager.default.fileExists(atPath: removed.path) { try FileManager.default.removeItem(at: removed) }
        var ids: Set<String> = []
        for path in try WebsiteTree.paths(in: archive.current.appendingPathComponent("removed")).map({ "removed/" + $0 }) {
            guard WebsiteLayout.isAllowed(path) else { throw WebsiteArchiveError.unexpectedFile(path) }
            try link(archive.current.appendingPathComponent(path).path, as: path)
            ids.insert(path.components(separatedBy: "/")[3])
        }
        // The day the crawl started: a crawl finished later must not record a second removal.
        let day = Self.day(progress.startedAt)
        for old in currentPages.values where pages[old.id]?.status != .ok {
            if old.status == .removed { pages[old.id] = old }
            guard old.status == .ok else { continue }
            var gone = old
            gone.status = .removed
            gone.removedOn = day
            pages[old.id] = gone
            ids.insert(old.id)
            for file in WebsiteLayout.pageFiles {
                let source = archive.current.appendingPathComponent(WebsiteLayout.page(old.id, file)).path
                if WebsiteTree.regularFileSize(source) != nil {
                    try link(source, as: WebsiteLayout.removedPage(old.id, on: day, file))
                }
            }
        }
        for old in currentAssets.values {
            let uses = old.uses.filter { ids.contains($0.page) }
            guard !uses.isEmpty else { continue }
            if try carry(old.path) { merge(old, uses: uses, into: &assets) }
            else { Log.error("Website \(archive.siteID): \(old.path), used by a removed page, is damaged or missing") }
        }
    }

    /// The settings imported by hand follow the copy. Always the ones of now: an import may have come
    /// while this crawl was suspended. A stray file in there never stops a crawl.
    private func carryPanel() throws {
        let staged = archive.staging.appendingPathComponent(WebsiteLayout.panel)
        if FileManager.default.fileExists(atPath: staged.path) { try FileManager.default.removeItem(at: staged) }
        let folder = archive.current.appendingPathComponent(WebsiteLayout.panel)
        guard WebsitePanel.isFolder(folder.path) else { return }
        for path in try WebsiteTree.paths(in: folder).map({ "\(WebsiteLayout.panel)/\($0)" }) {
            let source = archive.current.appendingPathComponent(path).path
            guard WebsiteLayout.isAllowed(path), WebsiteTree.regularFileSize(source) != nil else {
                Log.warn("Website \(archive.siteID): unknown file left out of the panel settings")
                continue
            }
            try link(source, as: path)
        }
    }

    /// Files written just before an interruption, which no list knows.
    private func dropUnlisted(pages: [String: WebsitePage], assets: [String: WebsiteAsset]) throws {
        let listed = Set(assets.values.map(\.path))
        for path in try WebsiteTree.paths(in: archive.staging) {
            let parts = path.components(separatedBy: "/")
            let isUnlisted = parts[0] == "assets" ? !listed.contains(path)
                : parts[0] == "pages" && parts.count == 3 && pages[parts[1]]?.status != .ok
            if isUnlisted { try FileManager.default.removeItem(at: archive.staging.appendingPathComponent(path)) }
        }
    }

    private func merge(_ old: WebsiteAsset, uses: [WebsiteAsset.Use], into assets: inout [String: WebsiteAsset]) {
        var asset = assets[old.sha256] ?? old
        if assets[old.sha256] == nil { asset.uses = [] }
        asset.add(urls: old.urls, uses: uses)
        assets[old.sha256] = asset
    }

    // MARK: - Files

    private func makeParent(of url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    private func replace(_ path: String, with data: Data) throws {
        let target = archive.staging.appendingPathComponent(path)
        try makeParent(of: target)
        let file = partialFile()
        try data.write(to: file)
        guard rename(file.path, target.path) == 0 else { throw WebsiteArchiveError.system("rename", errno) }
    }

    /// link(2): same file, same date, no copy. Never a clone.
    private func link(_ source: String, as path: String) throws {
        let target = archive.staging.appendingPathComponent(path)
        try makeParent(of: target)
        if unlink(target.path) != 0, errno != ENOENT { throw WebsiteArchiveError.system("unlink", errno) }
        guard Darwin.link(source, target.path) == 0 else { throw WebsiteArchiveError.system("link", errno) }
    }

    static func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
