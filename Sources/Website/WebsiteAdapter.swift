import Foundation

/// `pages/<id>/page.json`: what a page says, without its markup. An adapter adds what it knows.
struct WebsitePageDetails: Codable, Equatable {
    /// `sha256` leads to the file in `assets.json`; nil when it could not be had.
    struct Asset: Codable, Equatable { var url: String; var sha256: String? }

    var version = 1
    var url: String
    var slug: String
    var title: String
    var language: String?
    var description: String?
    var canonical: String?
    var robots: String?
    /// Open Graph and Twitter fields.
    var social: [String: String] = [:]
    var alternates: [WebsiteReferences.Alternate] = []
    var links: [String] = []
    /// Shown in the page but served by others: recorded, never downloaded.
    var embeds: [String] = []
    var assets: [Asset] = []
    var warnings: [String] = []
    /// What the public page does not tell.
    var unknown: [String] = []

    init(url: WebsiteURL, html: WebsiteHTML, references: WebsiteReferences) {
        self.url = url.absolute
        slug = Self.slug(url)
        title = html.title
        language = html.tags.first { $0.name == "html" }?["lang"]
        canonical = references.canonical?.absolute
        alternates = references.alternates
        links = references.links.map(\.absolute)
        warnings = html.warnings
        for tag in html.tags where tag.name == "meta" {
            guard let name = (tag["property"] ?? tag["name"])?.lowercased(), let content = tag["content"] else { continue }
            if name == "description" { description = description ?? content }
            if name == "robots" { robots = robots ?? content }
            if name.hasPrefix("og:") || name.hasPrefix("twitter:") { social[name] = social[name] ?? content }
        }
    }

    static func slug(_ url: WebsiteURL) -> String {
        let path = String(url.path.dropFirst())
        return path.removingPercentEncoding ?? path
    }
}

/// What a platform gives beyond plain HTML. The crawler makes every request itself, with the same
/// checks, pace and robots.txt: an adapter only says what to ask and how to read the answer.
protocol WebsiteAdapter {
    /// Written in the manifest and in the progress file: never change it.
    var name: String { get }
    /// From the first page of the site.
    func recognises(_ html: WebsiteHTML, page: WebsiteURL) -> Bool
    /// Hosts, besides the site, that serve its own files.
    var assetHosts: Set<String> { get }
    /// See `WebsiteFingerprint`.
    var volatilePatterns: [String] { get }
    /// Other addresses to ask for a page, by the file (of `WebsiteLayout.pageFiles`) that keeps the answer.
    func extraFiles(for page: WebsiteURL) -> [String: WebsiteURL]
    /// Completes `page.json`. `extras` holds the answers obtained; they may be malformed.
    func normalize(_ page: inout WebsitePageDetails, html: WebsiteHTML, extras: [String: Data])
}

extension WebsiteAdapter {
    var assetHosts: Set<String> { [] }
    var volatilePatterns: [String] { [] }
    func extraFiles(for page: WebsiteURL) -> [String: WebsiteURL] { [:] }
    func normalize(_ page: inout WebsitePageDetails, html: WebsiteHTML, extras: [String: Data]) {}
}

struct GenericWebsiteAdapter: WebsiteAdapter {
    let name = "generic"
    func recognises(_ html: WebsiteHTML, page: WebsiteURL) -> Bool { true }
}
