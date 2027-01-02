import Foundation

/// Something the public site does not tell, and why. Written down, never guessed.
struct WebsiteUnknown: Codable, Hashable {
    enum Reason: String, Codable {
        /// robots.txt asks not to read where it is.
        case robots
        /// Only the control panel has it.
        case notPublic = "not-public"
        /// The page could have said it and does not.
        case missing
        /// Asked and not obtained.
        case unavailable
        /// Obtained, and damaged.
        case unreadable
        /// Drawn by a script when the page opens.
        case script = "needs-javascript"
        /// Pictures of the page: not asked for, or not possible on this Mac at that moment.
        case notTaken = "not-taken"
        /// Served by others: not in the copy, so not in the pictures.
        case thirdParty = "third-party"
        /// It never stood still.
        case timedOut = "timed-out"
        /// Left out of the pictures on purpose.
        case omitted
    }

    var field: String
    var reason: Reason
}

/// `pages/<id>/page.json`: what a page says, without its markup. An adapter adds what it knows.
struct WebsitePageDetails: Codable, Equatable {
    /// `sha256` leads to the file in `assets.json`; nil when it could not be had.
    struct Asset: Codable, Equatable { var url: String; var sha256: String? }
    /// What the style sheets of a site may ask of `<html>` and `<body>`, as the server sent them.
    struct Element: Codable, Equatable { var id: String?; var classes: [String] }
    struct Collection: Codable, Equatable { var id: String?; var type: String?; var title: String?; var url: String? }

    var version = 1
    var url: String
    var slug: String
    /// As declared by the server: how to read the letters of `raw.html.txt`.
    var contentType: String?
    var html: Element?
    var body: Element?
    var title: String
    /// The title of the article or product, when the platform keeps it apart.
    var itemTitle: String?
    var collection: Collection?
    /// Dates as the page gives them; those given as a number are in UTC.
    var published: String?
    var updated: String?
    var author: String?
    /// Nil is "not told"; empty is "it has none".
    var tags: [String]?
    var categories: [String]?
    /// The articles before and after this one, as the page links them.
    var previous: WebsiteBlock.Link?
    var next: WebsiteBlock.Link?
    /// In Markdown.
    var excerpt: String?
    var featuredImage: WebsiteBlock.Image?
    var language: String?
    var description: String?
    var seoTitle: String?
    var seoDescription: String?
    var canonical: String?
    var robots: String?
    /// Open Graph and Twitter fields.
    var social: [String: String] = [:]
    var alternates: [WebsiteReferences.Alternate] = []
    var blocks: [WebsiteBlock] = []
    /// The pages this one lists, in its order.
    var items: [String]?
    var links: [String] = []
    /// Shown in the page but served by others: recorded, never downloaded.
    var embeds: [String] = []
    var assets: [Asset] = []
    var scripts: [WebsiteScript] = []
    /// Nil in copies made before they were looked for, like `layout`.
    var fonts: [WebsiteFont]?
    /// Measured while its pictures were taken.
    var layout: WebsitePageLayout?
    var warnings: [String] = []
    /// How its pictures were taken.
    var screenshots: WebsiteScreenshots.Record?
    /// What the public page does not tell.
    var unknown: [WebsiteUnknown] = []

    init(url: WebsiteURL, html: WebsiteHTML, references: WebsiteReferences) {
        self.url = url.absolute
        slug = Self.slug(url)
        title = html.title
        func element(_ name: String) -> Element? {
            html.tags.first { $0.name == name }.map { .init(id: $0["id"], classes: $0["class"]?.split(whereSeparator: \.isWhitespace).map(String.init) ?? []) }
        }
        (self.html, body) = (element("html"), element("body"))
        language = html.tags.first { $0.name == "html" }?["lang"]
        canonical = references.canonical?.absolute
        alternates = references.alternates
        links = references.links.map(\.absolute)
        warnings = html.warnings
        var articleTags: [String] = []
        for tag in html.tags where tag.name == "meta" {
            guard let name = (tag["property"] ?? tag["name"] ?? tag["itemprop"])?.lowercased(), let content = tag["content"] else { continue }
            switch name {
            case "description": description = description ?? content
            case "robots": robots = robots ?? content
            case "article:published_time", "datepublished": published = published ?? content
            case "article:modified_time", "datemodified": updated = updated ?? content
            case "author": author = author ?? content
            // Often the address of a social profile, which is not a name.
            case "article:author": if !content.contains("://") { author = author ?? content }
            case "article:tag": articleTags.append(content)
            case "article:section": categories = (categories ?? []) + [content]
            default: break
            }
            if name.hasPrefix("og:") || name.hasPrefix("twitter:") { social[name] = social[name] ?? content }
        }
        if !articleTags.isEmpty { tags = articleTags }
        readStructuredData(html)
    }

    /// schema.org, only for what describes the page itself.
    private mutating func readStructuredData(_ html: WebsiteHTML) {
        let articles = ["Article", "BlogPosting", "NewsArticle", "Product", "Event", "WebPage"]
        for node in html.all where html.tag(node)?.name == "script" && html.tag(node)?["type"]?.lowercased() == "application/ld+json" {
            guard let data = WebsiteJSONValue(Data(html.source(html.nodes[node].inner).utf8)) else {
                warnings.append("Dati strutturati non validi")
                continue
            }
            for entry in data.array ?? data["@graph"].array ?? [data] {
                guard (entry["@type"].strings ?? [entry["@type"].string ?? ""]).contains(where: articles.contains) else { continue }
                published = published ?? entry["datePublished"].string
                updated = updated ?? entry["dateModified"].string
                if author == nil {
                    let value: WebsiteJSONValue = entry["author"]
                    let first: String? = value.array?.first?["name"].string
                    author = value["name"].string ?? first ?? value.string
                }
                if tags == nil {
                    let value: WebsiteJSONValue = entry["keywords"]
                    let list: [String]? = value.string?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    tags = value.strings ?? list
                }
                categories = categories ?? entry["articleSection"].strings ?? entry["articleSection"].string.map { [$0] }
            }
        }
    }

    mutating func addUnknown(_ field: String, _ reason: WebsiteUnknown.Reason) {
        if !unknown.contains(where: { $0.field == field }) { unknown.append(.init(field: field, reason: reason)) }
    }

    /// Records as unknown each field that has no value.
    mutating func addUnknown(_ reason: WebsiteUnknown.Reason, unless known: KeyValuePairs<String, Bool>) {
        for (field, isKnown) in known where !isKnown { addUnknown(field, reason) }
    }

    /// Said once for the page: which blocks have settings is in the blocks.
    mutating func addUnknownBlockSettings() {
        if blocks.contains(where: { !$0.settingsKnown }) { addUnknown("blocks.settings", .notPublic) }
        for (index, block) in blocks.enumerated() where block.type == "form" && block.form == nil {
            addUnknown("blocks[\(index)].form", .script)
        }
    }

    static func slug(_ url: WebsiteURL) -> String {
        let path = String(url.path.dropFirst())
        return path.removingPercentEncoding ?? path
    }
}

/// A piece of a page, in reading order.
struct WebsiteBlock: Codable, Equatable {
    struct Link: Codable, Equatable { var text: String; var url: String }
    struct Point: Codable, Equatable { var x: Double; var y: Double }

    struct Image: Codable, Equatable {
        struct Resolution: Codable, Equatable {
            /// The original was asked for, and it is as wide as the page says it can be.
            var isConfirmed = false
            /// Of the saved file.
            var width: Int?
            var height: Int?
            /// The address that gave the file.
            var from: String?
        }

        var url: String
        var sha256: String?
        /// Nil when the page has no `alt` at all; empty is a choice (a decoration).
        var alt: String?
        /// In Markdown.
        var caption: String?
        var focalPoint: Point?
        var link: String?
        /// Size of the original, as declared by the page.
        var declaredWidth: Int?
        var declaredHeight: Int?
        var largestSrcset: Int?
        var resolution: Resolution?
    }

    struct Form: Codable, Equatable {
        struct Field: Codable, Equatable {
            var type: String
            var name: String?
            var label: String?
            var isRequired = false
            var placeholder: String?
            var options: [String]?
        }
        /// Recorded, never asked.
        var action: String?
        var method: String?
        var fields: [Field] = []
        var submit: String?
    }

    enum Region: String, Codable { case header, banner, content, preFooter = "pre-footer", footer, sidebar }

    struct Position: Codable, Equatable {
        /// Row and column from 0; `span` as the platform counts it.
        struct Cell: Codable, Equatable { var row: Int; var column: Int; var span: Int? }
        var section: String?
        /// From the outermost row to the innermost.
        var grid: [Cell]?
        /// CSS `grid-area` as written, by screen ("" is every screen).
        var areas: [String: String]?
    }

    /// As in the page; nil when it has none.
    var id: String?
    var type: String
    var typeCode: String?
    /// Nil only in copies made before it was looked for, like `isHidden`.
    var region: Region?
    /// A visitor does not see it, at least until a script shows it.
    var isHidden: Bool?
    /// The attribute, style or class that says so, of the block or of an element around it.
    var hiddenBy: String?
    /// For a block that only the drawing of the page showed to be hidden: a closed tab, a menu.
    static let notDrawn = "not drawn"
    /// Its element, counted from the top of `raw.html.txt`. Nil for loose text.
    var node: Int?
    var position: Position?
    var html: String
    var markdown: String
    var links: [Link] = []
    var buttons: [Link] = []
    var images: [Image] = []
    var embeds: [String] = []
    var videos: [Video]?
    var form: Form?
    /// `null` with `settingsKnown` false: the page does not publish them.
    var settings = WebsiteJSONValue.null
    var settingsKnown = false
}
