import CoreFoundation
import Foundation

/// The tags of a page, in order. Reads whatever a browser would forgive; never fails.
///
/// A small scanner and not XMLDocument: that one repairs a page by rewriting it, and gives up on
/// some real ones. Every search that found nothing is not repeated: a hostile page cannot make the
/// scan quadratic.
struct WebsiteHTML {
    struct Tag {
        let name: String
        let attributes: [String: String]
        subscript(_ attribute: String) -> String? { attributes[attribute] }
        func has(_ token: String, in attribute: String) -> Bool {
            attributes[attribute]?.lowercased().split(whereSeparator: \.isWhitespace).contains(Substring(token)) ?? false
        }
    }

    /// An element or a piece of text. The tree is a flat list in page order: the subtree of `i` is
    /// `i..<nodes[i].end`, so nobody has to recurse into a page nested a million times.
    struct Node {
        /// Position in `tags`; nil for text.
        let tag: Int?
        let parent: Int?
        fileprivate(set) var end: Int
        /// Bytes with and without the element's own tags.
        fileprivate(set) var outer: Range<Int>
        fileprivate(set) var inner: Range<Int>
    }

    private(set) var tags: [Tag] = []
    private(set) var nodes: [Node] = []
    private var bytes: [UInt8] = []
    private(set) var title = ""
    /// What is inside `<style>`.
    private(set) var styles: [String] = []
    private(set) var warnings: [String] = []

    init(_ data: Data, contentType: String = "") {
        let text: String
        if let utf8 = String(data: data, encoding: .utf8) { text = utf8 } else {
            text = Self.decode(data, contentType: contentType)
            if Self.charset(data, contentType) == nil || Self.charset(data, contentType)?.lowercased() == "utf-8" {
                warnings.append("Testo con caratteri non validi")
            }
        }
        bytes = Array(text.utf8)
        scan(bytes)
    }

    init(fragment: String) { self.init(Data(fragment.utf8)) }

    // MARK: - Tree

    func tag(_ node: Int) -> Tag? { nodes[node].tag.map { tags[$0] } }
    func source(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }
    var all: Range<Int> { nodes.indices }
    /// In bytes, as the ranges of the nodes.
    var length: Int { bytes.count }
    func subtree(_ node: Int) -> Range<Int> { node..<nodes[node].end }

    /// From the nearest. A page nested deeper than this is not a page anybody wrote.
    func ancestors(_ node: Int) -> [Int] {
        var found: [Int] = []
        var next = nodes[node].parent
        while let parent = next, found.count < 256 {
            found.append(parent)
            next = nodes[parent].parent
        }
        return found
    }

    func first(in range: Range<Int>, where matches: (Tag) -> Bool) -> Int? {
        range.first { tag($0).map(matches) ?? false }
    }

    /// The text of one text node, with its entities read.
    func text(_ node: Int) -> String {
        let text = source(nodes[node].outer)
        guard let parent = nodes[node].parent, let name = tag(parent)?.name, ["script", "style"].contains(name) else {
            return Self.unescape(text)
        }
        return text
    }

    /// What a visitor reads, on one line.
    func plainText(_ range: Range<Int>) -> String {
        var words: [Substring] = [], glued = "", node = range.lowerBound
        while node < range.upperBound {
            guard let tag = tag(node) else { glued += text(node); node += 1; continue }
            if Self.unread.contains(tag.name) { node = nodes[node].end; continue }
            if tag.name == "br" || Self.blockElements.contains(tag.name) { glued += " " }
            node += 1
        }
        words = glued.split(whereSeparator: \.isWhitespace)
        return words.joined(separator: " ")
    }

    static let unread: Set<String> = ["script", "style", "noscript", "template", "head"]
    static let blockElements: Set<String> = [
        "html", "body", "address", "article", "aside", "blockquote", "details", "dd", "div", "dl", "dt", "fieldset", "figcaption",
        "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "li", "main", "nav", "ol", "p", "pre",
        "section", "summary", "table", "tbody", "td", "tfoot", "th", "thead", "tr", "ul",
    ]
    private static let emptyElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr",
    ]

    /// Puts tags in their place the way browsers do, for the mistakes that are common.
    private struct Tree {
        private(set) var nodes: [Node] = []
        private var stack: [(node: Int, name: String)] = []
        private var open: [String: Int] = [:]

        mutating func text(_ range: Range<Int>) {
            guard !range.isEmpty else { return }
            nodes.append(Node(tag: nil, parent: stack.last?.node, end: nodes.count + 1, outer: range, inner: range))
        }

        /// `content` is given for the elements whose content is only text.
        mutating func element(_ name: String, _ tag: Int, _ range: Range<Int>, content: Range<Int>?, isEmpty: Bool) {
            closeImplied(by: name, at: range.lowerBound)
            let node = nodes.count
            nodes.append(Node(tag: tag, parent: stack.last?.node, end: node + 1, outer: range, inner: range.upperBound..<range.upperBound))
            if let content {
                nodes[node].inner = content
                nodes[node].outer = range.lowerBound..<content.upperBound
                guard !content.isEmpty else { return }
                nodes.append(Node(tag: nil, parent: node, end: node + 2, outer: content, inner: content))
                nodes[node].end = node + 2
            } else if !isEmpty, !WebsiteHTML.emptyElements.contains(name) {
                stack.append((node, name))
                open[name, default: 0] += 1
            }
        }

        var isInDrawing: Bool { open["svg", default: 0] > 0 }

        mutating func close(_ name: String, _ range: Range<Int>) {
            guard open[name, default: 0] > 0 else { return }
            // A stray `</b>` must not close the block it is in.
            if !WebsiteHTML.blockElements.contains(name) {
                let near = stack.reversed().prefix(64).prefix { $0.name == name || !WebsiteHTML.blockElements.contains($0.name) }
                guard near.contains(where: { $0.name == name }) else { return }
            }
            while let top = stack.last {
                pop(at: range.lowerBound, through: top.name == name ? range.upperBound : range.lowerBound)
                if top.name == name { return }
            }
        }

        mutating func finish(at end: Int) { while !stack.isEmpty { pop(at: end, through: end) } }

        private mutating func pop(at inner: Int, through outer: Int) {
            let top = stack.removeLast()
            open[top.name, default: 1] -= 1
            nodes[top.node].end = nodes.count
            nodes[top.node].inner = nodes[top.node].inner.lowerBound..<max(inner, nodes[top.node].inner.lowerBound)
            nodes[top.node].outer = nodes[top.node].outer.lowerBound..<max(outer, nodes[top.node].outer.upperBound)
        }

        private mutating func closeImplied(by name: String, at byte: Int) {
            func isOpen(_ names: Set<String>) -> Bool { stack.last.map { names.contains($0.name) } ?? false }
            if WebsiteHTML.blockElements.contains(name), isOpen(["p"]) { pop(at: byte, through: byte) }
            switch name {
            // A link cannot hold a link: the first was never closed.
            case "a": if open["a", default: 0] > 0 { close("a", byte..<byte) }
            case "li", "option": if isOpen([name]) { pop(at: byte, through: byte) }
            case "dt", "dd": if isOpen(["dt", "dd"]) { pop(at: byte, through: byte) }
            case "td", "th": if isOpen(["td", "th"]) { pop(at: byte, through: byte) }
            case "tr":
                if isOpen(["td", "th"]) { pop(at: byte, through: byte) }
                if isOpen(["tr"]) { pop(at: byte, through: byte) }
            default: break
            }
        }
    }

    // MARK: - Scanner

    private mutating func scan(_ bytes: [UInt8]) {
        var index = 0
        var absent: Set<String> = []
        var tree = Tree()
        /// Where the text not yet put in the tree begins.
        var pending = 0
        func flush(upTo end: Int) { if pending < end { tree.text(pending..<end) } }
        /// The end of the next `needle`, asked again only while it can still be there.
        func end(of needle: String, from start: Int) -> Int? {
            guard !absent.contains(needle) else { return nil }
            if let found = Self.find(Array(needle.utf8), in: bytes, from: start) { return found + needle.utf8.count }
            absent.insert(needle)
            return nil
        }
        while let open = bytes[index...].firstIndex(of: 0x3C) {
            index = open + 1
            guard index < bytes.count else { break }
            if Self.find(Array("!--".utf8), in: bytes, from: index, onlyThere: true) != nil {
                flush(upTo: open)
                if let close = end(of: "-->", from: index + 1) { index = close } else { warn("Commento HTML non chiuso") }
                pending = index
                continue
            }
            // `</name>`, and `<!doctype>` or `<?xml?>`, which say nothing.
            if [0x2F, 0x21, 0x3F].contains(bytes[index]) {
                let isClosing = bytes[index] == 0x2F
                guard !isClosing || (index + 1 < bytes.count && Self.isLetter(bytes[index + 1])), let close = end(of: ">", from: index) else { continue }
                flush(upTo: open)
                if isClosing {
                    let name = bytes[(index + 1)..<(close - 1)].prefix { $0 > 32 && $0 != 0x2F }
                    tree.close(String(decoding: name, as: UTF8.self).lowercased(), open..<close)
                    index = close
                    pending = close
                } else {
                    pending = close
                }
                continue
            }
            guard Self.isLetter(bytes[index]) else { continue }
            guard let (tag, after) = Self.tag(bytes, from: index) else {
                warn("Tag HTML non chiuso")
                flush(upTo: open)
                pending = bytes.count
                // Nothing after an unfinished tag can be told from its attributes, except once.
                guard absent.insert("tag").inserted else { break }
                continue
            }
            flush(upTo: open)
            pending = after
            tags.append(tag)
            index = after
            let isText = ["script", "style", "title", "textarea"].contains(tag.name)
            guard isText, let close = end(of: "</" + tag.name, from: after) else {
                if isText { warn("<\(tag.name)> non chiuso") }
                let isEmpty = isText || (tree.isInDrawing && bytes[after - 2] == 0x2F)
                tree.element(tag.name, tags.count - 1, open..<after, content: nil, isEmpty: isEmpty)
                continue
            }
            let range = after..<(close - tag.name.utf8.count - 2)
            let content = bytes[range]
            tree.element(tag.name, tags.count - 1, open..<after, content: range, isEmpty: false)
            index = close
            pending = end(of: ">", from: close) ?? bytes.count
            if tag.name == "style" { styles.append(String(decoding: content, as: UTF8.self)) }
            if tag.name == "title", title.isEmpty {
                title = Self.unescape(String(decoding: content, as: UTF8.self))
                    .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
        }
        flush(upTo: bytes.count)
        tree.finish(at: bytes.count)
        nodes = tree.nodes
    }

    private mutating func warn(_ text: String) { if !warnings.contains(text) { warnings.append(text) } }

    private static func tag(_ bytes: [UInt8], from start: Int) -> (Tag, Int)? {
        var index = start
        func isSpace(_ byte: UInt8) -> Bool { byte == 32 || (9...13).contains(byte) }
        func text(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }
        while index < bytes.count, !isSpace(bytes[index]), bytes[index] != 0x2F, bytes[index] != 0x3E { index += 1 }
        let name = text(start..<index).lowercased()
        var attributes: [String: String] = [:]
        while index < bytes.count {
            if bytes[index] == 0x3E { return (Tag(name: name, attributes: attributes), index + 1) }
            if isSpace(bytes[index]) || bytes[index] == 0x2F { index += 1; continue }
            let nameStart = index
            index += 1
            while index < bytes.count, !isSpace(bytes[index]), ![0x2F, 0x3E, 0x3D].contains(bytes[index]) { index += 1 }
            let attribute = text(nameStart..<index).lowercased()
            while index < bytes.count, isSpace(bytes[index]) { index += 1 }
            var value = ""
            if index < bytes.count, bytes[index] == 0x3D {
                index += 1
                while index < bytes.count, isSpace(bytes[index]) { index += 1 }
                guard index < bytes.count else { return nil }
                let quote = bytes[index]
                if quote == 0x22 || quote == 0x27 {
                    guard let close = bytes[(index + 1)...].firstIndex(of: quote) else { return nil }
                    value = text(index + 1..<close)
                    index = close + 1
                } else {
                    let valueStart = index
                    while index < bytes.count, !isSpace(bytes[index]), bytes[index] != 0x3E { index += 1 }
                    value = text(valueStart..<index)
                }
            }
            if attributes[attribute] == nil { attributes[attribute] = unescape(value) }
        }
        return nil
    }

    private static func isLetter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }

    /// `needle` is lowercase ASCII.
    private static func find(_ needle: [UInt8], in bytes: [UInt8], from start: Int, onlyThere: Bool = false) -> Int? {
        guard start >= 0, start + needle.count <= bytes.count else { return nil }
        for index in start...(onlyThere ? start : bytes.count - needle.count) {
            var length = 0
            while length < needle.count {
                let byte = bytes[index + length]
                guard ((65...90).contains(byte) ? byte + 32 : byte) == needle[length] else { break }
                length += 1
            }
            if length == needle.count { return index }
        }
        return nil
    }

    // MARK: - Text

    private static let entities = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{A0}",
                                   "agrave": "à", "egrave": "è", "eacute": "é", "igrave": "ì", "ograve": "ò", "ugrave": "ù",
                                   "rsquo": "’", "lsquo": "‘", "ldquo": "“", "rdquo": "”", "ndash": "–", "mdash": "—",
                                   "hellip": "…", "laquo": "«", "raquo": "»", "middot": "·", "copy": "©", "euro": "€"]

    /// An unknown name is left as it is: `?a=1&copy=2` in an address is not a copyright sign, so a
    /// name counts only with its semicolon.
    static func unescape(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = "", rest = Substring(text)
        while let start = rest.firstIndex(of: "&") {
            out += rest[..<start]
            rest = rest[start...]
            let body = rest.dropFirst().prefix(12)
            if let end = body.firstIndex(of: ";"), let value = entity(body[..<end]) {
                out += value
                rest = rest[rest.index(after: end)...]
            } else {
                out += "&"
                rest = rest.dropFirst()
            }
        }
        return out + rest
    }

    private static func entity(_ name: Substring) -> String? {
        guard name.first == "#" else { return entities[String(name)] }
        let digits = name.dropFirst()
        let isHex = digits.first == "x" || digits.first == "X"
        guard let code = isHex ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits), code != 0,
              let scalar = UnicodeScalar(code) else { return nil }
        return String(Character(scalar))
    }

    private static func charset(_ data: Data, _ contentType: String) -> String? {
        for text in [contentType, String(decoding: data.prefix(2048), as: UTF8.self)] {
            guard let start = text.range(of: "charset=", options: .caseInsensitive)?.upperBound else { continue }
            let name = text[start...].drop { $0 == "\"" || $0 == "'" }.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }
            if !name.isEmpty { return String(name) }
        }
        return nil
    }

    private static func decode(_ data: Data, contentType: String) -> String {
        if let name = charset(data, contentType), name.lowercased() != "utf-8" {
            let encoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if encoding != kCFStringEncodingInvalidId,
               let text = String(data: data, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))) { return text }
            // Latin-1 gives every byte a character: nothing is lost.
            return String(data: data, encoding: .isoLatin1) ?? ""
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// What a page points to, resolved and in order of appearance.
struct WebsiteReferences {
    struct Alternate: Codable, Equatable { var language: String; var url: String }

    /// Where a visitor can go: links, canonical address, translations, next and previous page.
    private(set) var links: [WebsiteURL] = []
    /// What the page needs to look as it does.
    private(set) var resources: [WebsiteURL] = []
    /// Other pages shown inside this one.
    private(set) var frames: [WebsiteURL] = []
    private(set) var canonical: WebsiteURL?
    private(set) var alternates: [Alternate] = []
    /// What the addresses of the page start from.
    let base: WebsiteURL

    init(_ html: WebsiteHTML, base address: WebsiteURL) {
        base = html.tags.first { $0.name == "base" && $0["href"] != nil }?["href"].flatMap(address.resolve) ?? address
        var seen: [WebsiteURL: Set<Int>] = [:]
        func add(_ text: String?, to list: WritableKeyPath<WebsiteReferences, [WebsiteURL]>, _ kind: Int) {
            guard let text, !text.trimmingCharacters(in: .whitespaces).isEmpty, let url = base.resolve(text),
                  seen[url, default: []].insert(kind).inserted else { return }
            self[keyPath: list].append(url)
        }
        func link(_ text: String?) { add(text, to: \.links, 0) }
        func resource(_ text: String?) { add(text, to: \.resources, 1) }
        func css(_ text: String) { Self.addresses(inCSS: text).forEach(resource) }

        for tag in html.tags {
            switch tag.name {
            case "a", "area":
                // `#top` is this page again.
                if tag["href"]?.trimmingCharacters(in: .whitespaces).hasPrefix("#") != true { link(tag["href"]) }
            case "link":
                if tag.has("canonical", in: "rel") {
                    link(tag["href"])
                    canonical = canonical ?? tag["href"].flatMap(base.resolve)
                }
                if tag.has("next", in: "rel") || tag.has("prev", in: "rel") { link(tag["href"]) }
                if tag.has("alternate", in: "rel"), let language = tag["hreflang"], let url = tag["href"].flatMap(base.resolve) {
                    link(tag["href"])
                    alternates.append(Alternate(language: language, url: url.absolute))
                }
                let isResource = ["stylesheet", "icon", "apple-touch-icon", "apple-touch-icon-precomposed", "mask-icon",
                                  "preload", "modulepreload", "manifest"].contains { tag.has($0, in: "rel") }
                if isResource {
                    resource(tag["href"])
                    Self.addresses(inSrcset: tag["imagesrcset"] ?? "").forEach(resource)
                }
            case "meta":
                let name = (tag["property"] ?? tag["name"] ?? "").lowercased()
                if ["og:image", "og:image:url", "og:image:secure_url", "twitter:image", "twitter:image:src"].contains(name) {
                    resource(tag["content"])
                }
            case "img", "source", "video", "audio", "track", "script", "embed", "input", "image", "use":
                for attribute in ["src", "data-src", "data-image", "poster"] { resource(tag[attribute]) }
                for attribute in ["srcset", "data-srcset"] { Self.addresses(inSrcset: tag[attribute] ?? "").forEach(resource) }
                if tag.name == "image" || tag.name == "use", let target = tag["href"] ?? tag["xlink:href"], !target.hasPrefix("#") {
                    resource(target)
                }
            case "object": resource(tag["data"])
            case "iframe", "frame": add(tag["src"] ?? tag["data-src"], to: \.frames, 2)
            default: break
            }
            if let style = tag["style"] { css(style) }
        }
        html.styles.forEach(css)
    }

    static func addresses(inSrcset text: String) -> [String] { candidates(inSrcset: text).map(\.address) }

    /// Each candidate is an address, which may contain commas, and an optional size.
    static func candidates(inSrcset text: String) -> [(address: String, width: Int?)] {
        var found: [(address: String, width: Int?)] = [], rest = Substring(text)
        while true {
            rest = rest.drop { $0.isWhitespace || $0 == "," }
            guard !rest.isEmpty else { return found }
            var address = rest.prefix { !$0.isWhitespace }
            rest = rest[address.endIndex...]
            var width: Int?
            if address.last == "," {
                while address.last == "," { address.removeLast() }
            } else {
                let size = rest.prefix { $0 != "," }
                rest = rest[size.endIndex...]
                width = size.split(whereSeparator: \.isWhitespace).first { $0.last == "w" }.flatMap { Int($0.dropLast()) }
            }
            found.append((String(address), width))
        }
    }

    private static let cssAddress = try! NSRegularExpression(
        pattern: #"url\(\s*(?:"([^"]*)"|'([^']*)'|([^"'()\s]+))\s*\)|@import\s+(?:"([^"]*)"|'([^']*)')"#, options: [.caseInsensitive])
    private static let cssComment = try! NSRegularExpression(pattern: #"/\*[^*]*\*+(?:[^/*][^*]*\*+)*/"#)

    /// `url()` (images, fonts) and `@import`.
    static func addresses(inCSS css: String) -> [String] {
        guard css.contains("(") || css.contains("@") else { return [] }
        let all = NSRange(css.startIndex..., in: css)
        let text = css.contains("/*") ? cssComment.stringByReplacingMatches(in: css, range: all, withTemplate: " ") : css
        let matches = cssAddress.matches(in: text, range: NSRange(text.startIndex..., in: text))
        let found: [String] = matches.compactMap { match -> String? in
            let range: Range<String.Index>? = (1...5).lazy.compactMap { Range(match.range(at: $0), in: text) }.first
            return range.map { String(text[$0]) }
        }
        return found.filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.lowercased().hasPrefix("data:") }
    }

    /// The same style sheet with other addresses; nil leaves one as it is.
    static func replaceAddresses(inCSS css: String, with replacement: (String) throws -> String?) rethrows -> String {
        guard css.contains("(") || css.contains("@") else { return css }
        var out = "", cursor = css.startIndex
        for match in cssAddress.matches(in: css, range: NSRange(css.startIndex..., in: css)) {
            guard let whole = Range(match.range, in: css), let group = (1...5).first(where: { match.range(at: $0).location != NSNotFound }),
                  let address = Range(match.range(at: group), in: css), let new = try replacement(String(css[address])) else { continue }
            out += css[cursor..<whole.lowerBound]
            out += group > 3 ? "@import \"\(new)\"" : "url(\"\(new)\")"
            cursor = whole.upperBound
        }
        return out + css[cursor...]
    }
}

/// A sitemap, or a list of sitemaps. A broken file gives what comes before the damage.
final class WebsiteSitemap: NSObject, XMLParserDelegate {
    private(set) var pages: [String] = []
    private(set) var sitemaps: [String] = []
    /// The translations declared for each page.
    private(set) var translations: [[WebsiteReferences.Alternate]] = []
    private(set) var isDamaged = false
    private var declared: [WebsiteReferences.Alternate] = []
    private var path: [String] = []
    private var text = ""

    init(_ data: Data) {
        super.init()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        isDamaged = !parser.parse()
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        path.append(name)
        text = ""
        if name == "xhtml:link", let language = attributes["hreflang"], let href = attributes["href"] {
            pages.append(href)
            declared.append(.init(language: language, url: href))
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, foundCDATA block: Data) { text += String(decoding: block, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "loc", path.count >= 2 {
            let address = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch path[path.count - 2] {
            case "url": pages.append(address)
            case "sitemap": sitemaps.append(address)
            default: break
            }
        }
        if name == "url" {
            if !declared.isEmpty { translations.append(declared) }
            declared = []
        }
        path.removeLast()
        text = ""
    }
}
