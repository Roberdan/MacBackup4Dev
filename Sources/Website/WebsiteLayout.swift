import Foundation

/// The only file names an archive may hold. None comes from the site: a page at `/downloads`
/// or a file called `x.db` would match the user's exclusions and vanish from the backup, and
/// `../` could leave the archive. Every path read or written passes through `isAllowed`.
enum WebsiteLayout {
    static let index = "index.json"
    static let assets = "assets.json"
    static let manifest = "manifest.json"
    static let progress = ".progress.json"
    static let rawHTML = "raw.html.txt"
    /// The rules of the site's style sheets that a page needs. In here it leads to `assets/` of the copy.
    static let pageStyles = "page.css"
    static let pageFiles = Set([rawHTML, "raw.json.txt", "page.json", pageStyles] + WebsiteScreen.allCases.flatMap { [$0.file, $0.oldFile] })
    static let siteFiles: Set<String> = ["robots.txt.txt", "navigation.json", "redirects.json",
                                         "languages.json", "settings.json", "code.json"]

    /// HTML and scripts are left out: a double click in the Finder must never run them.
    static let assetExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "avif", "svg", "ico", "bmp", "tif", "tiff", "heic",
        "woff", "woff2", "ttf", "otf", "eot", "css",
        "pdf", "txt", "csv", "xml", "json", "ics", "rtf", "epub", "zip",
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp",
        "mp3", "m4a", "wav", "ogg", "mp4", "m4v", "mov", "webm", "bin",
    ]

    static func safeExtension(_ candidate: String) -> String {
        let lower = candidate.lowercased()
        return assetExtensions.contains(lower) ? lower : "bin"
    }

    static func page(_ id: String, _ file: String) -> String { "pages/\(id)/\(file)" }
    static func removedPage(_ id: String, on date: String, _ file: String) -> String { "removed/\(date)/pages/\(id)/\(file)" }
    static func asset(_ sha256: String, _ ext: String) -> String { "assets/\(sha256.prefix(2))/\(sha256).\(ext)" }
    /// The settings imported by hand: beside the crawl, with a list of their own (`WebsitePanel`).
    static let panel = "panel"
    static func isPanel(_ path: String) -> Bool { path.hasPrefix(panel + "/") }
    static func panelFile(_ original: String, _ ext: String) -> String {
        "\(panel)/files/\(WebsiteHash.hex(Data(original.utf8)).prefix(32)).\(safeExtension(ext))"
    }
    static func sitemap(_ url: WebsiteURL) -> String { "site/sitemap/\(url.id).xml.txt" }
    static func style(_ url: WebsiteURL) -> String { "site/styles/\(url.id).css.txt" }

    static func isAllowed(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        switch (parts.count, parts[0]) {
        case (1, _): return [index, assets, manifest].contains(path)
        case (2, "site"): return siteFiles.contains(parts[1])
        case (3, "site"):
            let suffix = parts[1] == "sitemap" ? ".xml.txt" : ".css.txt"
            return ["sitemap", "styles"].contains(parts[1]) && parts[2].hasSuffix(suffix)
                && isHex(String(parts[2].dropLast(suffix.count)), 32)
        case (3, "pages"): return isHex(parts[1], 32) && pageFiles.contains(parts[2])
        case (2, panel): return [manifest, WebsitePanel.reenter].contains(parts[1])
        case (3, panel):
            let name = parts[2].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            return parts[1] == "files" && name.count == 2 && isHex(name[0], 32) && assetExtensions.contains(name[1])
        case (3, "assets"):
            let name = parts[2].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            return name.count == 2 && isHex(name[0], 64) && parts[1] == name[0].prefix(2)
                && assetExtensions.contains(name[1])
        case (5, "removed"):
            return isDate(parts[1]) && parts[2] == "pages" && isHex(parts[3], 32) && pageFiles.contains(parts[4])
        default: return false
        }
    }

    static func isHex(_ text: String, _ length: Int) -> Bool {
        text.utf8.count == length && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func isDate(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return bytes.count == 10 && bytes.indices.allSatisfy {
            $0 == 4 || $0 == 7 ? bytes[$0] == 45 : (48...57).contains(bytes[$0])
        }
    }
}

struct WebsitePage: Codable, Equatable {
    enum Status: String, Codable { case ok, notFound = "404", offsite, redirect, error, removed }

    var url: String
    var id: String
    var slug = ""
    var title = ""
    var parent: String?
    var order: Int?
    var status = Status.ok
    /// The day of the crawl that no longer found it; its files are in `removed/<day>/`.
    var removedOn: String?

    init?(url: String, status: Status = .ok) {
        guard let address = WebsiteURL(url) else { return nil }
        self.url = address.absolute
        id = address.id
        self.status = status
    }
}

struct WebsiteIndex: Codable, Equatable {
    var version = 1
    var pages: [WebsitePage]
}

/// Old addresses and where they lead, to be set up again on a rebuilt site.
struct WebsiteRedirectList: Codable, Equatable {
    struct Redirect: Codable, Equatable { var from: String; var to: String; var status: Int }

    var version = 1
    var redirects: [Redirect]
}

struct WebsiteAsset: Codable, Equatable {
    struct Use: Codable, Hashable { var page: String; var block: String? }

    var sha256: String
    var ext: String
    var size: Int64
    var contentType: String
    var urls: [String]
    var uses: [Use]

    var path: String { WebsiteLayout.asset(sha256, ext) }

    /// Sorted, so an unchanged site gives an identical file whatever the crawl order was.
    mutating func add(urls newURLs: [String], uses newUses: [Use]) {
        urls = Array(Set(urls + newURLs)).sorted()
        uses = Array(Set(uses + newUses)).sorted { ($0.page, $0.block ?? "") < ($1.page, $1.block ?? "") }
    }
}

struct WebsiteAssetList: Codable, Equatable {
    var version = 1
    var assets: [WebsiteAsset]
}

/// The only file that changes at every crawl.
struct WebsiteManifest: Codable, Equatable {
    struct File: Codable, Equatable { var sha256: String; var size: Int64 }
    /// A version of a file on the server: the next crawl asks for it only if it is no longer this one.
    struct Known: Codable, Equatable { var path: String; var contentType: String; var validator: WebsiteValidator }
    /// `ignored`: how many requests the `Disallow` rules of the site would have stopped.
    struct Robots: Codable, Equatable { var policy: WebsiteRobotsPolicy; var ignored: Int }

    var version = 1
    var siteID: String
    var siteURL: String
    var generation: String
    var startedAt: Date
    var finishedAt: Date
    var adapter: String
    var toolVersion: String
    /// False for a first copy cut short on purpose (a path, a number of pages).
    var complete: Bool
    var pages: Int
    var removedPages: Int
    var assets: Int
    var robots: Robots?
    /// Every file except this one and the settings of the panel.
    var files: [String: File]
    /// By address. Here and not in `index.json`: a server may change them with the content unchanged.
    var known: [String: Known]?
    /// When the whole site was last read: a crawl of one path refreshes the copy, not this date.
    var wholeCrawlAt: Date?
    /// What the crawl had to say. The progress file that held it goes away with the exchange.
    var warnings: [String]?
    var failures: [WebsiteProgress.Failure]?

    /// This very crawl read the whole site.
    var isWholeCrawl: Bool { complete && wholeCrawlAt == finishedAt }
    var bytes: Int64 { files.values.reduce(0) { $0 + $1.size } }

    static func read(from folder: URL) -> WebsiteManifest? {
        WebsiteJSON.read(WebsiteManifest.self, folder.appendingPathComponent(WebsiteLayout.manifest))
    }

    /// Paths missing, altered or not listed: also how a copy mixing two generations is recognised.
    func problems(in folder: URL) throws -> [String] {
        let found = try WebsiteTree.files(in: folder)
        var problems = found.keys.filter { files[$0] == nil }
        for (path, file) in files where found[path] != file { problems.append(path) }
        return (problems + (try WebsitePanel.problems(in: folder))).sorted()
    }
}

enum WebsiteJSON {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    static func read<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }
}

enum WebsiteTree {
    /// Every file of a crawl with its hash, except the manifest and the progress file.
    /// Refuses anything the layout does not know, links included.
    static func files(in folder: URL) throws -> [String: WebsiteManifest.File] {
        var files: [String: WebsiteManifest.File] = [:]
        for path in try paths(in: folder) where path != WebsiteLayout.manifest && path != WebsiteLayout.progress && !WebsiteLayout.isPanel(path) {
            let full = folder.path + "/" + path
            guard WebsiteLayout.isAllowed(path), let size = regularFileSize(full) else {
                throw WebsiteArchiveError.unexpectedFile(path)
            }
            files[path] = try .init(sha256: WebsiteHash.hex(fileAt: full), size: size)
        }
        return files
    }

    static func paths(in folder: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter {
            var info = stat()
            guard lstat(folder.path + "/" + $0, &info) == 0 else { throw WebsiteArchiveError.system("lstat", errno) }
            return info.st_mode & S_IFMT != S_IFDIR
        }
    }

    static func regularFileSize(_ path: String) -> Int64? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return info.st_size
    }
}
