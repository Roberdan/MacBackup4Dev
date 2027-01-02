import Foundation
import UniformTypeIdentifiers

/// Writes a saved page again with other addresses: every file of the copy where `place` says it is, nothing
/// served by others. Used for the pictures, the rebuild export and the offline preview.
final class WebsitePageRewriter {
    enum Use {
        /// For the isolated renderer: with its scripts, without videos and sounds.
        case picture
        /// For a person or an agent, in any browser: no script at all, not even the site's own.
        case reading
    }
    /// In the copy for the renderer, the number of the elements to be measured.
    static let mark = "data-macbackup4dev"
    /// The address to write for a file, given the one it had; nil leaves it out.
    typealias Place = (_ rewriter: WebsitePageRewriter, _ asset: WebsiteAsset, _ url: WebsiteURL, _ isInStyleSheet: Bool) throws -> String?

    /// Hosts of what was left out because others serve it.
    private(set) var leftOut: Set<String> = []
    private(set) var hasMedia = false

    private let html: WebsiteHTML
    private let base: WebsiteURL
    /// Address → hash; nil for a file of the site that could not be had.
    private let known: [String: String?]
    private let assets: [String: WebsiteAsset]
    private let use: Use
    private let place: Place
    /// Where a link to a page goes; nil leaves the address it had.
    private let link: (WebsiteURL) -> String?
    private var placed: Set<String> = []

    init(_ page: WebsitePageDetails, _ html: WebsiteHTML, base: WebsiteURL, assets: [String: WebsiteAsset], use: Use,
         link: @escaping (WebsiteURL) -> String? = { _ in nil }, place: @escaping Place) {
        (self.html, self.base, self.assets, self.use, self.link, self.place) = (html, base, assets, use, link, place)
        known = Dictionary(page.assets.map { ($0.url, $0.sha256) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: - Page

    /// The whole page; `head` comes before anything of its own.
    func page(head: String, marking marked: Set<Int> = []) throws -> String {
        let start = html.first(in: html.all) { _ in true }.map { html.nodes[$0].outer.lowerBound } ?? 0
        let prologue = html.source(0..<start)
        let doctype = prologue.range(of: "<!doctype[^>]*>", options: [.regularExpression, .caseInsensitive]).map { String(prologue[$0]) } ?? ""
        // The mark says UTF-8 whatever the page declares. The policy comes before anything of the page:
        // the rest of the prologue is dropped because a comment left open there would swallow it.
        var out = "\u{FEFF}\(doctype)\(head)"
        var cursor = start
        for node in html.all {
            guard let tag = html.tag(node), html.nodes[node].outer.lowerBound >= cursor else { continue }
            let (outer, inner) = (html.nodes[node].outer, html.nodes[node].inner)
            out += html.source(cursor..<outer.lowerBound)
            cursor = inner.lowerBound
            switch tag.name {
            case "script" where use == .reading:
                cursor = afterScript(node)
                continue
            case "script":
                if let src = tag["src"], try file(src) == nil { cursor = afterScript(node); continue }
            case "style":
                out += html.source(outer.lowerBound..<inner.lowerBound) + (try css(html.source(inner), base: base, isStyleSheet: false))
                cursor = inner.upperBound
                continue
            case "base": continue
            case "meta" where tag["http-equiv"] != nil: continue
            case "link":
                if !tag.has("canonical", in: "rel") {
                    let isShown = tag.has("stylesheet", in: "rel") || (use == .reading && tag.has("icon", in: "rel"))
                    guard isShown, let href = tag["href"], try file(href) != nil else { continue }
                }
            default: break
            }
            let written = try startTag(tag, node) ?? html.source(outer.lowerBound..<inner.lowerBound)
            guard marked.contains(node) else { out += written; continue }
            let name = written.utf8.index(written.startIndex, offsetBy: tag.name.utf8.count + 1)
            out += "\(written[..<name]) \(Self.mark)=\"\(node)\"\(written[name...])"
        }
        return out + html.source(cursor..<max(cursor, html.length))
    }

    /// The node of a script ends before its end tag.
    private func afterScript(_ node: Int) -> Int {
        let end = html.nodes[node].outer.upperBound
        let next = html.source(end..<min(end + 256, html.length))
        guard next.lowercased().hasPrefix("</script"), let close = next.firstIndex(of: ">") else { return end }
        return end + next[...close].utf8.count
    }

    private static let addresses: Set<String> = ["src", "data-src", "data-image", "poster", "background"]
    private static let frames: Set<String> = ["iframe", "frame", "object", "embed", "applet"]

    /// Nil when the tag can stay as it is.
    private func startTag(_ tag: WebsiteHTML.Tag, _ node: Int) throws -> String? {
        var attributes = tag.attributes
        if Self.frames.contains(tag.name) {
            // An empty box of the same size.
            for name in ["src", "data-src", "data"] { if let address = attributes.removeValue(forKey: name) { leaveOut(address) } }
            attributes["srcdoc"] = nil
        }
        let parent = html.nodes[node].parent.flatMap { html.tag($0)?.name }
        if ["video", "audio"].contains(tag.name) || (tag.name == "source" && ["video", "audio"].contains(parent)) {
            hasMedia = true
            if use == .picture { for name in ["src", "data-src"] { attributes[name] = nil } }
        }
        for (name, value) in attributes {
            switch name {
            case _ where Self.addresses.contains(name):
                attributes[name] = try file(value) ?? Self.nothing(value)
            case "href" where use == .reading && ["a", "area"].contains(tag.name): attributes[name] = try target(value)
            case "action", "formaction", "onclick", "onload", "onerror":
                // The policy stops them already; a page to read has no use for them.
                if use == .reading { attributes[name] = nil }
            case "href", "xlink:href":
                if ["image", "use", "link"].contains(tag.name), !value.hasPrefix("#"), !tag.has("canonical", in: "rel") {
                    attributes[name] = try file(value) ?? Self.nothing(value)
                }
            case "srcset", "data-srcset":
                attributes[name] = try WebsiteReferences.candidates(inSrcset: value).compactMap { candidate in
                    try file(candidate.address).map { $0 + (candidate.width.map { " \($0)w" } ?? "") }
                }.joined(separator: ", ")
            case "style": attributes[name] = try css(value, base: base, isStyleSheet: false)
            // A local file has no origin to compare, and a style sheet is no longer the same bytes.
            case "integrity", "crossorigin", "ping", "loading": attributes[name] = nil
            default: break
            }
        }
        if tag.name == "img" || tag.name == "source" {
            showLazyImage(tag, &attributes)
        }
        guard attributes != tag.attributes else { return nil }
        let list = attributes.sorted { $0.key < $1.key }.filter { !$0.key.contains(where: { "\"'<>=`".contains($0) }) }
        let written: [String] = list.map { " \($0.key)=\"\(Self.escape($0.value))\"" }
        return "<\(tag.name)\(written.joined())>"
    }

    /// What a script would do when the image comes into view.
    private func showLazyImage(_ tag: WebsiteHTML.Tag, _ attributes: inout [String: String]) {
        func isPlaced(_ name: String) -> Bool { attributes[name].map(placed.contains) ?? false }
        // A `src` beside `data-src` is only what fills the place meanwhile.
        if isPlaced("data-src") { attributes["src"] = attributes["data-src"] }
        else if !isPlaced("src"), isPlaced("data-image") { attributes["src"] = attributes["data-image"] }
        if attributes["srcset"]?.isEmpty != false { attributes["srcset"] = attributes["data-srcset"]?.isEmpty == false ? attributes["data-srcset"] : nil }

        // Style sheets keep the image transparent until the script says that it is there, and that script is
        // often served by others.
        guard tag.name == "img", ["data-src", "data-image", "data-srcset"].contains(where: { tag[$0] != nil }),
              isPlaced("src") || attributes["srcset"] != nil else { return }
        let classes = (tag["class"] ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
        attributes["class"] = (classes.filter { !Self.waiting.contains($0) && !Self.shown.contains($0) } + Self.shown).joined(separator: " ")
    }
    /// The names used by Squarespace and by the most common library, lazysizes.
    private static let waiting: Set<String> = ["loading", "lazyload", "lazyloading"]
    private static let shown = ["loaded", "lazyloaded"]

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

    private func leaveOut(_ address: String) {
        guard !Self.isInside(address), let url = base.resolve(address), known[url.secured.absolute] == nil else { return }
        leftOut.insert(url.host)
    }

    private func target(_ address: String) throws -> String {
        guard !address.hasPrefix("#"), let url = base.resolve(address) else {
            return address.lowercased().filter { !$0.isWhitespace && $0.unicodeScalars.allSatisfy { $0.value > 32 } }.hasPrefix("javascript:") ? "#" : address
        }
        let fragment = address.firstIndex(of: "#").map { "#" + WebsiteURL.encode(address[address.index(after: $0)...]) } ?? ""
        if known[url.secured.absolute] != nil, let saved = try file(address) { return saved }
        return (link(url) ?? url.absolute) + fragment
    }

    private func file(_ address: String, from start: WebsiteURL? = nil, isStyleSheet: Bool = false) throws -> String? {
        guard !Self.isInside(address), let url = (start ?? base).resolve(address)?.secured else { return nil }
        guard let saved = known[url.absolute] else {
            leftOut.insert(url.host)
            return nil
        }
        guard let sha256 = saved, let asset = assets[sha256] else { return nil }
        if UTType(filenameExtension: Self.fileExtension(asset))?.conforms(to: .audiovisualContent) == true {
            hasMedia = true
            if use == .picture { return nil }
        }
        guard let address = try place(self, asset, url, isStyleSheet) else { return nil }
        placed.insert(address)
        return address
    }

    /// WebKit tells what a local file is from its name, and the archive calls scripts `.bin`.
    static func fileExtension(_ asset: WebsiteAsset) -> String {
        guard asset.ext == "bin" else { return asset.ext }
        if asset.contentType.contains("javascript") { return "js" }
        let ext = UTType(mimeType: asset.contentType)?.preferredFilenameExtension ?? "bin"
        return WebsiteLayout.assetExtensions.contains(ext) ? ext : "bin"
    }

    /// `isStyleSheet`: a file of its own, whose addresses start from where it is; otherwise it is in the page.
    func css(_ text: String, base: WebsiteURL, isStyleSheet: Bool) throws -> String {
        try WebsiteReferences.replaceAddresses(inCSS: text) { address in
            Self.isInside(address) || address.hasPrefix("#") ? nil : try file(address, from: base, isStyleSheet: isStyleSheet) ?? "data:,"
        }
    }
}
