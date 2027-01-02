import Foundation

/// A page as it was read, for the adapter.
struct WebsitePageSource {
    let url: WebsiteURL
    let html: WebsiteHTML
    /// What relative addresses start from.
    let base: WebsiteURL
    /// The answers obtained by `extraFiles`; they may be malformed.
    var extras: [String: Data] = [:]
    /// Why the others were not.
    var missing: [String: WebsiteUnknown.Reason] = [:]
}

/// `site/settings.json`: what the public pages say about the whole site.
struct WebsiteSettings: Codable, Equatable {
    var version = 1
    var adapter: String
    /// The page they were read from.
    var page: String
    /// `json` (the platform's own data) or `html`.
    var source = "html"
    var title: String?
    var language: String?
    var generator: String?
    /// Only what the platform publishes, by the names it uses.
    var platform: [String: WebsiteJSONValue] = [:]
    var cookieBanner: WebsiteCode.CookieBanner?
    var unknown: [WebsiteUnknown] = []

    init(adapter: String, _ source: WebsitePageSource) {
        self.adapter = adapter
        page = source.url.absolute
        func meta(_ name: String) -> String? { source.html.tags.first { $0.name == "meta" && ($0["property"] ?? $0["name"])?.lowercased() == name }?["content"] }
        title = meta("og:site_name")
        generator = meta("generator")
        language = source.html.tags.first { $0.name == "html" }?["lang"]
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
    /// Where to get a file, the best address first; the next is asked only if one gives nothing. All
    /// the addresses of one file must give the same list.
    func downloads(for file: WebsiteURL) -> [WebsiteURL]
    /// The same content of another page in another order: not worth a request.
    func isRepeatedView(_ page: WebsiteURL) -> Bool
    /// Cuts a page (nil), or one element of it, into blocks.
    func blocks(_ source: WebsitePageSource, in root: Int?) -> [WebsiteBlock]
    /// Completes `page.json`, which already has the blocks and what any page says.
    func normalize(_ page: inout WebsitePageDetails, source: WebsitePageSource)
    func settings(_ source: WebsitePageSource) -> WebsiteSettings
    /// Scripts every site of the platform has.
    func isPlatformCode(_ src: WebsiteURL?, _ code: String) -> Bool
    /// A part of the page (banner, footer…) by the names only this platform uses.
    func region(_ tag: WebsiteHTML.Tag) -> WebsiteBlock.Region?
    /// Elements that hold blocks of the author.
    func isBlock(_ tag: WebsiteHTML.Tag) -> Bool
    /// Menu entries that open other entries, besides `<li>`.
    func isMenuFolder(_ tag: WebsiteHTML.Tag) -> Bool
}

extension WebsiteAdapter {
    var assetHosts: Set<String> { [] }
    var volatilePatterns: [String] { [] }
    func extraFiles(for page: WebsiteURL) -> [String: WebsiteURL] { [:] }
    func downloads(for file: WebsiteURL) -> [WebsiteURL] { [file] }
    func isRepeatedView(_ page: WebsiteURL) -> Bool { false }
    func blocks(_ source: WebsitePageSource, in root: Int?) -> [WebsiteBlock] {
        var reader = WebsiteBlockReader(html: source.html, base: source.base)
        reader.platformRegion = region
        return reader.blocks(in: root ?? reader.root)
    }
    func normalize(_ page: inout WebsitePageDetails, source: WebsitePageSource) {
        if page.featuredImage == nil, let image = page.social["og:image"].flatMap(source.base.resolve) {
            page.featuredImage = .init(url: image.secured.absolute, alt: page.social["og:image:alt"])
        }
        if page.isArticle { page.readItemLinks(source) }
        page.addUnknown(.missing, unless: [
            "collection": page.collection != nil, "published": page.published != nil, "updated": page.updated != nil,
            "author": page.author != nil, "tags": page.tags != nil, "categories": page.categories != nil,
            "excerpt": page.excerpt != nil, "featuredImage": page.featuredImage != nil,
        ])
        page.addUnknownBlockSettings()
    }
    func settings(_ source: WebsitePageSource) -> WebsiteSettings { WebsiteSettings(adapter: name, source) }
    func isPlatformCode(_ src: WebsiteURL?, _ code: String) -> Bool { false }
    func region(_ tag: WebsiteHTML.Tag) -> WebsiteBlock.Region? { nil }
    func isBlock(_ tag: WebsiteHTML.Tag) -> Bool { false }
    func isMenuFolder(_ tag: WebsiteHTML.Tag) -> Bool { false }
}

struct GenericWebsiteAdapter: WebsiteAdapter {
    let name = "generic"
    func recognises(_ html: WebsiteHTML, page: WebsiteURL) -> Bool { true }
}
