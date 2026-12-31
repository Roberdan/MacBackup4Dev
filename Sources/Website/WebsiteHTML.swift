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

    private(set) var tags: [Tag] = []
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
        scan(Array(text.utf8))
    }

    // MARK: - Scanner

    private mutating func scan(_ bytes: [UInt8]) {
        var index = 0
        var absent: Set<String> = []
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
                if let close = end(of: "-->", from: index + 1) { index = close } else { warn("Commento HTML non chiuso") }
                continue
            }
            guard Self.isLetter(bytes[index]) else { continue }
            guard let (tag, after) = Self.tag(bytes, from: index) else {
                warn("Tag HTML non chiuso")
                // Nothing after an unfinished tag can be told from its attributes, except once.
                guard absent.insert("tag").inserted else { break }
                continue
            }
            tags.append(tag)
            index = after
            guard ["script", "style", "title", "textarea"].contains(tag.name) else { continue }
            guard let close = end(of: "</" + tag.name, from: after) else {
                warn("<\(tag.name)> non chiuso")
                continue
            }
            let content = bytes[after..<(close - tag.name.utf8.count - 2)]
            index = close
            if tag.name == "style" { styles.append(String(decoding: content, as: UTF8.self)) }
            if tag.name == "title", title.isEmpty {
                title = Self.unescape(String(decoding: content, as: UTF8.self))
                    .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
        }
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

    init(_ html: WebsiteHTML, base address: WebsiteURL) {
        let base = html.tags.first { $0.name == "base" && $0["href"] != nil }?["href"].flatMap(address.resolve) ?? address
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

    /// Each candidate is an address, which may contain commas, and an optional size.
    static func addresses(inSrcset text: String) -> [String] {
        var found: [String] = [], rest = Substring(text)
        while true {
            rest = rest.drop { $0.isWhitespace || $0 == "," }
            guard !rest.isEmpty else { return found }
            var address = rest.prefix { !$0.isWhitespace }
            rest = rest[address.endIndex...]
            if address.last == "," {
                while address.last == "," { address.removeLast() }
            } else {
                rest = rest.drop { $0 != "," }
            }
            found.append(String(address))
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
        return cssAddress.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            (1...5).lazy.compactMap { Range(match.range(at: $0), in: text) }.first.map { String(text[$0]) }
        }.filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.lowercased().hasPrefix("data:") }
    }
}

/// A sitemap, or a list of sitemaps. A broken file gives what comes before the damage.
final class WebsiteSitemap: NSObject, XMLParserDelegate {
    private(set) var pages: [String] = []
    private(set) var sitemaps: [String] = []
    private(set) var isDamaged = false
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
        if name == "xhtml:link", attributes["hreflang"] != nil, let href = attributes["href"] { pages.append(href) }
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
        path.removeLast()
        text = ""
    }
}
