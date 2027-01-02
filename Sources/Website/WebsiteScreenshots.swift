import Foundation

/// The pictures of the saved pages: taken again only when the page or one of its files changed.
/// Nothing here can stop a copy: what goes wrong is written in the page.
struct WebsiteScreenshots {
    /// In `page.json`. Kept with the pictures, so an unchanged page is never opened again.
    struct Record: Codable, Equatable {
        struct Shot: Codable, Equatable {
            var width: Int
            var height: Int
            var isCut = false
            var isUnsettled = false
            var imagesNotLoaded = 0
        }

        /// What the pictures show: the page and its files.
        var source: String
        var desktop: Shot?
        var mobile: Shot?
        /// Who serves what is missing from them.
        var leftOut: [String] = []
        var hasMedia = false

        subscript(_ screen: WebsiteScreen) -> Shot? {
            get { screen == .desktop ? desktop : mobile }
            set { if screen == .desktop { desktop = newValue } else { mobile = newValue } }
        }
        var shots: [Shot] { [desktop, mobile].compactMap { $0 } }
    }

    struct Counts: Equatable { var taken = 0, kept = 0, failed = 0 }

    /// Opens the camera on a folder; nil takes no pictures.
    typealias OpenCamera = (URL) throws -> WebsiteCamera

    /// Raised when the same page would be drawn differently: every picture is taken again.
    private static let version = 3
    private static let warning = "Immagine della pagina"
    private static let maxFailuresInARow = 3
    /// Pictures can be larger than the site itself: the disk must never fill up for them.
    static let minimumFreeBytes: Int64 = 5_000_000_000

    private let staging: WebsiteStaging
    private let isCancelled: () -> Bool
    private let folder: URL
    private var camera: WebsiteCamera?
    private var failuresInARow = 0
    private(set) var counts = Counts()
    /// Why no picture could be taken from a certain point on.
    private(set) var problem: String?

    /// Must be on the main thread when there is a camera. Throws `WebsiteCameraError.cancelled` between
    /// two pages, with what was done already in its place.
    static func take(_ pages: [WebsitePage], in staging: WebsiteStaging, camera open: OpenCamera?, isCancelled: @escaping () -> Bool,
                     freeBytes: (URL) -> Int64? = Self.freeBytes) throws -> WebsiteScreenshots {
        var stage = WebsiteScreenshots(staging: staging, isCancelled: isCancelled)
        defer { try? FileManager.default.removeItem(at: stage.folder) }
        for page in pages {
            if isCancelled() { throw WebsiteCameraError.cancelled }
            try autoreleasepool { try stage.take(page, open, freeBytes) }
        }
        return stage
    }

    private init(staging: WebsiteStaging, isCancelled: @escaping () -> Bool) {
        self.staging = staging
        self.isCancelled = isCancelled
        // WebKit compares addresses as written: no links on the way.
        let partial = staging.archive.partial.path
        let real = realpath(partial, nil).map { path in defer { free(path) }; return String(cString: path) } ?? partial
        folder = URL(fileURLWithPath: real, isDirectory: true).appendingPathComponent("render-\(UUID().uuidString)", isDirectory: true)
    }

    static func freeBytes(_ url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    private mutating func take(_ page: WebsitePage, _ open: OpenCamera?, _ freeBytes: (URL) -> Int64?) throws {
        let path = WebsiteLayout.page(page.id, "page.json")
        guard var details = WebsiteJSON.read(WebsitePageDetails.self, staging.archive.staging.appendingPathComponent(path)) else { return }
        let source = try self.source(details, page.id)
        // This crawl has written the page anew: how the pictures were taken is in the last copy.
        let old = details.screenshots != nil ? details : WebsiteJSON.read(WebsitePageDetails.self, staging.archive.current.appendingPathComponent(path))
        let last = old?.screenshots
        var record = last?.source == source ? last! : Record(source: source)
        var missing: [WebsiteScreen] = []
        for screen in WebsiteScreen.allCases {
            if record[screen] != nil, try staging.carry(WebsiteLayout.page(page.id, screen.file)) { counts.kept += 1; continue }
            record[screen] = nil
            missing.append(screen)
        }

        // What was measured goes with the pictures it was measured on.
        let styles = WebsiteLayout.page(page.id, WebsiteLayout.pageStyles)
        var layout = last?.source == source ? old?.layout ?? .init() : .init()
        for screen in missing { layout[screen] = nil }
        if missing.contains(.desktop) { try staging.discard(styles) } else { _ = try staging.carry(styles) }

        var failures: [String] = []
        var wasTried = false
        if !missing.isEmpty, let camera = try camera(open, freeBytes) {
            wasTried = true
            failures = try shoot(details, page.id, missing, camera, &record, &layout)
            failuresInARow = failures.isEmpty ? 0 : failuresInARow + 1
            if failuresInARow >= Self.maxFailuresInARow { try checkCamera(camera) }
        }
        for screen in missing where record[screen] == nil { try staging.discard(WebsiteLayout.page(page.id, screen.file)) }
        for screen in WebsiteScreen.allCases { try staging.discard(WebsiteLayout.page(page.id, screen.oldFile)) }

        details.screenshots = record.shots.isEmpty ? nil : record
        details.layout = layout == .init() ? nil : layout
        layout.correct(&details.blocks)
        if details.layout != nil { details.fonts = WebsiteFont.merge(details.fonts ?? [], used: layout.fonts) }
        details.warnings = details.warnings.filter { !$0.hasPrefix(Self.warning) } + failures + Self.cuts(record)
        details.unknown = details.unknown.filter { !$0.field.hasPrefix("screenshots") } + Self.unknown(record, missing: wasTried ? .unavailable : .notTaken)
        if WebsiteScreen.allCases.contains(where: { record[$0] != nil && layout[$0] == nil }) { details.addUnknown("screenshots.layout", .unavailable) }
        if record.desktop != nil, WebsiteTree.regularFileSize(staging.archive.staging.appendingPathComponent(styles).path) == nil {
            details.addUnknown("screenshots.styles", .unavailable)
        }
        try staging.write(WebsiteJSON.encode(details), to: path)
    }

    /// `raw.html.txt` keeps its bytes when only volatile values changed, so this does not change either.
    private func source(_ page: WebsitePageDetails, _ id: String) throws -> String {
        let files = page.assets.map { "\($0.url) \($0.sha256 ?? "-")" }.sorted()
        let html = WebsiteHash.hex(try staging.read(WebsiteLayout.page(id, WebsiteLayout.rawHTML)))
        return WebsiteHash.hex(Data((["\(Self.version)", html, page.contentType ?? ""] + files).joined(separator: "\n").utf8))
    }

    private static func cuts(_ record: Record) -> [String] {
        WebsiteScreen.allCases.compactMap { screen in
            record[screen].flatMap { $0.isCut ? "\(warning) tagliata (\(screen.rawValue)): solo i primi \($0.height) punti" : nil }
        }
    }

    private static func unknown(_ record: Record, missing reason: WebsiteUnknown.Reason) -> [WebsiteUnknown] {
        var unknown = WebsiteScreen.allCases.filter { record[$0] == nil }.map { WebsiteUnknown(field: "screenshots.\($0.rawValue)", reason: reason) }
        func add(_ field: String, _ reason: WebsiteUnknown.Reason, if isTrue: Bool) {
            if isTrue { unknown.append(.init(field: "screenshots." + field, reason: reason)) }
        }
        guard !record.shots.isEmpty else { return unknown }
        add("images", .script, if: record.shots.contains { $0.imagesNotLoaded > 0 })
        add("thirdParty", .thirdParty, if: !record.leftOut.isEmpty)
        add("media", .omitted, if: record.hasMedia)
        add("bottom", .omitted, if: record.shots.contains(where: \.isCut))
        add("settled", .timedOut, if: record.shots.contains(where: \.isUnsettled))
        return unknown
    }

    // MARK: - Camera

    /// Opened for the first page that needs it: an unchanged site never starts WebKit.
    private mutating func camera(_ open: OpenCamera?, _ freeBytes: (URL) -> Int64?) throws -> WebsiteCamera? {
        guard let open, problem == nil else { return nil }
        if let free = freeBytes(staging.archive.folder), free < Self.minimumFreeBytes {
            give(up: "poco spazio libero sul disco")
            return nil
        }
        if let camera { return camera }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            camera = try open(folder)
        } catch { give(up: error.localizedDescription) }
        return camera
    }

    private mutating func give(up reason: String) {
        problem = reason
        camera = nil
        Log.warn("Website \(staging.archive.siteID): no more screenshots: \(reason)")
    }

    /// Several failures in a row: if a blank page fails too, it is not the pages' fault, and waiting for
    /// the time limit of every other one would take hours.
    private mutating func checkCamera(_ camera: WebsiteCamera) throws {
        failuresInARow = 0
        let copy = try newCopy()
        defer { try? FileManager.default.removeItem(at: copy) }
        let page = copy.appendingPathComponent("index.html")
        try Data("<!doctype html><p>.</p>".utf8).write(to: page)
        do { _ = try camera.shoot(page, on: .mobile, isCancelled: isCancelled) }
        catch WebsiteCameraError.cancelled { throw WebsiteCameraError.cancelled }
        catch { give(up: error.localizedDescription) }
    }

    private func newCopy() throws -> URL {
        let copy = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        return copy
    }

    /// Fills the record and returns what went wrong.
    private mutating func shoot(_ page: WebsitePageDetails, _ id: String, _ screens: [WebsiteScreen], _ camera: WebsiteCamera,
                                _ record: inout Record, _ layout: inout WebsitePageLayout) throws -> [String] {
        var failures: [String] = []
        func fail(_ screen: String, _ error: Error) throws {
            if let error = error as? WebsiteCameraError, error == .cancelled { throw error }
            Log.warn("Website \(staging.archive.siteID): screenshot of page \(id) (\(screen)) failed: \(error.localizedDescription)")
            failures.append("\(Self.warning) non riuscita (\(screen)): \(error.localizedDescription)")
        }
        do {
            let copy = try newCopy()
            defer { try? FileManager.default.removeItem(at: copy) }
            let html = WebsiteHTML(try staging.read(WebsiteLayout.page(id, WebsiteLayout.rawHTML)), contentType: page.contentType ?? "")
            let written = try WebsiteRenderCopy.write(page, html, assets: staging.progress.assets, archive: staging.archive.staging, to: copy)
            record.leftOut = written.copy.leftOut.sorted()
            record.hasMedia = written.copy.hasMedia
            let probe = WebsiteProbe(nodes: page.blocks.map(\.node), items: page.items ?? [], base: written.copy.base)
            for screen in screens {
                do {
                    let shot = try camera.shoot(written.index, on: screen, probe: probe, isCancelled: isCancelled)
                    try staging.write(shot.data, to: WebsiteLayout.page(id, screen.file))
                    record[screen] = .init(width: shot.width, height: shot.height, isCut: shot.isCut, isUnsettled: shot.isUnsettled,
                                           imagesNotLoaded: shot.imagesNotLoaded)
                    if var measured = shot.layout {
                        measured.content = WebsitePageLayout.content(measured.blocks, of: page.blocks, width: Double(measured.width))
                        layout[screen] = measured
                    }
                    if let styles = shot.styles { try staging.write(Data(inArchive(styles).utf8), to: WebsiteLayout.page(id, WebsiteLayout.pageStyles)) }
                    counts.taken += 1
                } catch {
                    try fail(screen.rawValue, error)
                    counts.failed += 1
                }
            }
        } catch let error where (error as? WebsiteCameraError) != .cancelled {
            try fail("copia", error)
            counts.failed += screens.count
        }
        return failures
    }

    private static let copied = try! NSRegularExpression(pattern: #"(?<=["'(])file:[^"'()\s]*/([0-9a-f]{64})\.[a-z0-9]+"#)

    /// The temporary copy goes away: its addresses become those of the archive, from the folder of the page.
    private func inArchive(_ styles: String) -> String {
        WebsiteProbe.replace(Self.copied, in: styles) { sha256 in staging.progress.assets[sha256].map { "../../" + $0.path } ?? "data:," }
    }
}

extension WebsiteProbe {
    /// The first group of each match is a hash, and the whole match is the address of that file.
    static func replace(_ address: NSRegularExpression, in text: String, with new: (String) -> String) -> String {
        var out = "", cursor = text.startIndex
        for match in address.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let whole = Range(match.range, in: text), let hash = Range(match.range(at: 1), in: text) else { continue }
            out += text[cursor..<whole.lowerBound] + new(String(text[hash]))
            cursor = whole.upperBound
        }
        return out + text[cursor...]
    }
}
