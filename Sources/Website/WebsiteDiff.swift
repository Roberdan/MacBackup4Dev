import Foundation

/// What changed in the pages between two copies of one site. Reads both, writes nothing.
struct WebsiteDiff: Equatable {
    struct Change: Equatable { var url: String; var parts: [String] }

    private static let parts = [(WebsiteLayout.rawHTML, "pagina"), ("raw.json.txt", "dati della piattaforma"),
                                ("page.json", "contenuti o file usati")]

    var added: [String] = []
    var removed: [String] = []
    var changed: [Change] = []

    init(from old: URL, to new: URL, adapters: [WebsiteAdapter] = [SquarespaceAdapter()]) throws {
        let (before, after) = (try Copy(old), try Copy(new))
        let patterns = adapters.first { $0.name == after.manifest.adapter }?.volatilePatterns ?? []
        let fingerprint = try WebsiteFingerprint(adding: patterns)
        added = after.pages.filter { before.pages[$0.key] == nil }.map(\.value.url).sorted()
        removed = before.pages.filter { after.pages[$0.key] == nil }.map(\.value.url).sorted()
        for (id, page) in after.pages where before.pages[id] != nil {
            let parts = try Self.parts.filter { file, _ in
                let path = WebsiteLayout.page(id, file)
                let (was, now) = (before.manifest.files[path], after.manifest.files[path])
                // Same bytes, or a file neither copy has.
                if was == now { return false }
                guard was != nil, now != nil else { return true }
                return try fingerprint.value(before.read(path), path: path) != fingerprint.value(after.read(path), path: path)
            }
            if !parts.isEmpty { changed.append(.init(url: page.url, parts: parts.map(\.1))) }
        }
        changed.sort { $0.url < $1.url }
    }

    private struct Copy {
        let folder: URL
        let manifest: WebsiteManifest
        let pages: [String: WebsitePage]

        init(_ folder: URL) throws {
            guard let manifest = WebsiteManifest.read(from: folder) else { throw WebsiteArchiveError.missingFile(WebsiteLayout.manifest) }
            guard let index = WebsiteJSON.read(WebsiteIndex.self, folder.appendingPathComponent(WebsiteLayout.index)) else {
                throw WebsiteArchiveError.missingFile(WebsiteLayout.index)
            }
            self.folder = folder
            self.manifest = manifest
            pages = Dictionary(index.pages.filter { $0.status == .ok }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }

        func read(_ path: String) throws -> Data {
            guard WebsiteLayout.isAllowed(path) else { throw WebsiteArchiveError.invalidPath(path) }
            let file = folder.appendingPathComponent(path)
            guard WebsiteTree.regularFileSize(file.path) != nil else { throw WebsiteArchiveError.missingFile(path) }
            return try Data(contentsOf: file)
        }
    }
}
