import Foundation
import UniformTypeIdentifiers

/// A temporary copy of an archived page that needs nothing but its own folder: every address of a
/// saved file leads to that file, what is served by others is taken out. The archive is only read.
struct WebsiteRenderCopy {
    /// Hosts of what was left out because others serve it.
    private(set) var leftOut: Set<String> = []
    /// Videos and sounds are not drawn: some formats make the player go and ask for more by itself.
    private(set) var hasMedia = false

    static let policy = "default-src file: data: blob: 'unsafe-inline' 'unsafe-eval'; object-src 'none'; form-action 'none'; base-uri 'none'"

    private let html: WebsiteHTML
    private let base: WebsiteURL
    private let folder: URL
    /// Address → hash; nil for a file of the site that could not be had.
    private let known: [String: String?]
    private let assets: [String: WebsiteAsset]
    private let archive: URL
    private var local: [String: URL] = [:]

    /// Writes the copy in `folder`, which must exist and be on the volume of the archive.
    /// `page.assets` says which file each address is; `assets` is by hash.
    @discardableResult
    static func write(_ page: WebsitePageDetails, _ html: WebsiteHTML, assets: [String: WebsiteAsset], archive: URL,
                      to folder: URL) throws -> (index: URL, copy: WebsiteRenderCopy) {
        guard let url = WebsiteURL(page.url) else { throw WebsiteArchiveError.invalidPage(page.url) }
        var copy = WebsiteRenderCopy(page, html, base: WebsiteReferences(html, base: url).base, assets, archive, folder)
        let index = folder.appendingPathComponent("index.html")
        try Data(copy.rewritten().utf8).write(to: index)
        return (index, copy)
    }

    private init(_ page: WebsitePageDetails, _ html: WebsiteHTML, base: WebsiteURL, _ assets: [String: WebsiteAsset],
                 _ archive: URL, _ folder: URL) {
        (self.html, self.base, self.assets, self.archive, self.folder) = (html, base, assets, archive, folder)
        known = Dictionary(page.assets.map { ($0.url, $0.sha256) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: - Page

    private mutating func rewritten() throws -> String {
        let start = html.first(in: html.all) { _ in true }.map { html.nodes[$0].outer.lowerBound } ?? 0
        let prologue = html.source(0..<start)
        let doctype = prologue.range(of: "<!doctype[^>]*>", options: [.regularExpression, .caseInsensitive]).map { String(prologue[$0]) } ?? ""
        // The mark says UTF-8 whatever the page declares. The policy comes before anything of the page:
        // the rest of the prologue is dropped because a comment left open there would swallow it.
        var out = "\u{FEFF}\(doctype)<meta http-equiv=\"Content-Security-Policy\" content=\"\(Self.policy)\">"
            + "<style>::-webkit-scrollbar { display: none }</style>"
        var cursor = start
        for node in html.all {
            guard let tag = html.tag(node), html.nodes[node].outer.lowerBound >= cursor else { continue }
            let (outer, inner) = (html.nodes[node].outer, html.nodes[node].inner)
            out += html.source(cursor..<outer.lowerBound)
            cursor = inner.lowerBound
            switch tag.name {
            case "script":
                if let src = tag["src"], try file(src) == nil { cursor = outer.upperBound; continue }
            case "style":
                out += html.source(outer.lowerBound..<inner.lowerBound) + (try css(html.source(inner), base: base))
                cursor = inner.upperBound
                continue
            case "base": continue
            case "meta" where tag["http-equiv"] != nil: continue
            case "link":
                if !tag.has("canonical", in: "rel") {
                    guard tag.has("stylesheet", in: "rel"), let href = tag["href"], try file(href) != nil else { continue }
                }
            default: break
            }
            out += try startTag(tag, node) ?? html.source(outer.lowerBound..<inner.lowerBound)
        }
        return out + html.source(cursor..<max(cursor, html.length))
    }

    private static let addresses: Set<String> = ["src", "data-src", "data-image", "poster", "background"]
    private static let frames: Set<String> = ["iframe", "frame", "object", "embed", "applet"]

    /// Nil when the tag can stay as it is.
    private mutating func startTag(_ tag: WebsiteHTML.Tag, _ node: Int) throws -> String? {
        var attributes = tag.attributes
        if Self.frames.contains(tag.name) {
            // An empty box of the same size.
            for name in ["src", "data-src", "data"] { if let address = attributes.removeValue(forKey: name) { leaveOut(address) } }
            attributes["srcdoc"] = nil
        }
        let parent = html.nodes[node].parent.flatMap { html.tag($0)?.name }
        if ["video", "audio"].contains(tag.name) || (tag.name == "source" && ["video", "audio"].contains(parent)) {
            hasMedia = true
            for name in ["src", "data-src"] { attributes[name] = nil }
        }
        for (name, value) in attributes {
            switch name {
            case _ where Self.addresses.contains(name):
                attributes[name] = try file(value)?.absoluteString ?? Self.nothing(value)
            case "href", "xlink:href":
                if ["image", "use", "link"].contains(tag.name), !value.hasPrefix("#"), !tag.has("canonical", in: "rel") {
                    attributes[name] = try file(value)?.absoluteString ?? Self.nothing(value)
                }
            case "srcset", "data-srcset":
                attributes[name] = try WebsiteReferences.candidates(inSrcset: value).compactMap { candidate in
                    try file(candidate.address).map { $0.absoluteString + (candidate.width.map { " \($0)w" } ?? "") }
                }.joined(separator: ", ")
            case "style": attributes[name] = try css(value, base: base)
            // A local file has no origin to compare, and a style sheet is no longer the same bytes.
            case "integrity", "crossorigin", "ping", "loading": attributes[name] = nil
            default: break
            }
        }
        if tag.name == "img" || tag.name == "source" {
            // What a script would do when the image comes into view.
            if attributes["src"]?.hasPrefix("file:") != true, let lazy = attributes["data-src"], lazy.hasPrefix("file:") { attributes["src"] = lazy }
            if attributes["srcset"]?.isEmpty != false { attributes["srcset"] = attributes["data-srcset"]?.isEmpty == false ? attributes["data-srcset"] : nil }
        }
        guard attributes != tag.attributes else { return nil }
        let list = attributes.sorted { $0.key < $1.key }.filter { !$0.key.contains(where: { "\"'<>=`".contains($0) }) }
        return "<\(tag.name)" + list.map { " \($0.key)=\"\(Self.escape($0.value))\"" }.joined() + ">"
    }

    private static func escape(_ text: String) -> String {
        [("&", "&amp;"), ("\"", "&quot;"), ("<", "&lt;"), (">", "&gt;")].reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }

    // MARK: - Files

    private static func isInside(_ address: String) -> Bool {
        let start = address.trimmingCharacters(in: .whitespaces).prefix(5).lowercased()
        return start == "data:" || start == "blob:"
    }
    /// An address that gives nothing, unless the content is in the address itself.
    private static func nothing(_ address: String) -> String { isInside(address) || address.isEmpty ? address : "data:," }

    private mutating func leaveOut(_ address: String) {
        guard !Self.isInside(address), let url = base.resolve(address), known[url.secured.absolute] == nil else { return }
        leftOut.insert(url.host)
    }

    private mutating func file(_ address: String, from start: WebsiteURL? = nil) throws -> URL? {
        guard !Self.isInside(address), let url = (start ?? base).resolve(address)?.secured else { return nil }
        guard let saved = known[url.absolute] else {
            leftOut.insert(url.host)
            return nil
        }
        guard let sha256 = saved, let asset = assets[sha256] else { return nil }
        if let done = local[sha256] { return done }
        let ext = Self.fileExtension(asset)
        guard UTType(filenameExtension: ext)?.conforms(to: .audiovisualContent) != true else { hasMedia = true; return nil }
        let copy = folder.appendingPathComponent("\(sha256).\(ext)"), original = archive.appendingPathComponent(asset.path)
        // Before reading it: style sheets can import each other in a circle.
        local[sha256] = copy
        if ext == "css" {
            try Data(css(String(decoding: Data(contentsOf: original), as: UTF8.self), base: url).utf8).write(to: copy)
        } else if link(original.path, copy.path) != 0 {
            throw WebsiteArchiveError.system("link", errno)
        }
        return copy
    }

    /// WebKit tells what a local file is from its name, and the archive calls scripts `.bin`.
    private static func fileExtension(_ asset: WebsiteAsset) -> String {
        guard asset.ext == "bin" else { return asset.ext }
        if asset.contentType.contains("javascript") { return "js" }
        let ext = UTType(mimeType: asset.contentType)?.preferredFilenameExtension ?? "bin"
        return WebsiteLayout.assetExtensions.contains(ext) ? ext : "bin"
    }

    private mutating func css(_ text: String, base: WebsiteURL) throws -> String {
        try WebsiteReferences.replaceAddresses(inCSS: text) { address in
            Self.isInside(address) || address.hasPrefix("#") ? nil : try file(address, from: base)?.absoluteString ?? "data:,"
        }
    }
}
