import Foundation

/// Where each element of a page is, and whether the page hides it: from the names its author and its
/// platform gave, before anything is drawn. Every answer is kept: a page can be nested very deep.
final class WebsitePlacement {
    struct Place { var region = WebsiteBlock.Region.content; var isInContent = false; var hiddenBy: String? }

    private let html: WebsiteHTML
    /// The names only this platform uses; they win over the general ones.
    private let platform: (WebsiteHTML.Tag) -> WebsiteBlock.Region?
    private var known: [Int: Place] = [:]

    init(_ html: WebsiteHTML, platform: @escaping (WebsiteHTML.Tag) -> WebsiteBlock.Region? = { _ in nil }) {
        (self.html, self.platform) = (html, platform)
    }

    func place(_ node: Int) -> Place {
        var chain: [Int] = [], next: Int? = node, place = Place()
        while let node = next {
            if let done = known[node] { place = done; break }
            chain.append(node)
            next = html.nodes[node].parent
        }
        for node in chain.reversed() {
            if let tag = html.tag(node) { enter(tag, &place) }
            known[node] = place
        }
        return place
    }

    /// The nearest name wins: a banner inside the header is a banner.
    private func enter(_ tag: WebsiteHTML.Tag, _ place: inout Place) {
        place.hiddenBy = place.hiddenBy ?? Self.hides(tag)
        guard !["html", "body"].contains(tag.name) else { return }
        let role = tag["role"]?.lowercased()
        if tag.name == "main" || role == "main" { (place.region, place.isInContent) = (.content, true) }
        if tag.name == "article" { place.isInContent = true }
        if let region = platform(tag) ?? landmark(tag.name, role, place) ?? named(tag, place) { place.region = region }
    }

    /// The header and the footer of an article are the article's.
    private func landmark(_ name: String, _ role: String?, _ place: Place) -> WebsiteBlock.Region? {
        if name == "aside" || role == "complementary" { return .sidebar }
        guard !place.isInContent else { return nil }
        if (name == "header" && role == nil) || role == "banner" { return .header }
        if (name == "footer" && role == nil) || role == "contentinfo" { return .footer }
        return nil
    }

    private func named(_ tag: WebsiteHTML.Tag, _ place: Place) -> WebsiteBlock.Region? {
        if let region = tag["id"].flatMap({ Self.region(Self.words($0)) }) { return region }
        for name in tag["class"]?.split(whereSeparator: \.isWhitespace) ?? [] {
            guard let region = Self.region(Self.words(name)) else { continue }
            // A card in the content has a "header" too.
            if place.isInContent, region == .header || region == .footer { continue }
            return region
        }
        return nil
    }

    // MARK: - Names

    private static let fillers: Set<String> = [
        "wrapper", "wrap", "inner", "outer", "container", "blocks", "block", "area", "region", "host", "site", "top", "bottom", "middle",
        "global", "layout", "main", "left", "right", "primary", "secondary",
    ]
    private static let regions: [[String]: WebsiteBlock.Region] = [
        ["header"]: .header, ["masthead"]: .header, ["mobile", "header"]: .header,
        ["banner"]: .banner, ["hero"]: .banner, ["page", "header"]: .banner, ["page", "banner"]: .banner, ["page", "hero"]: .banner,
        ["hero", "banner"]: .banner, ["banner", "image"]: .banner, ["hero", "image"]: .banner,
        ["pre", "footer"]: .preFooter, ["prefooter"]: .preFooter,
        ["footer"]: .footer, ["page", "footer"]: .footer, ["colophon"]: .footer,
        ["sidebar"]: .sidebar, ["side", "bar"]: .sidebar,
    ]

    /// Only whole names: `cookie-banner` and `has-sidebar` are something else.
    static func region(_ words: [String]) -> WebsiteBlock.Region? { regions[words.filter { !fillers.contains($0) }] }

    /// `preFooter-blocks` → pre, footer, blocks.
    static func words<Text: StringProtocol>(_ name: Text) -> [String] {
        var words: [String] = [], word = "", wasLower = false
        func end() { if !word.isEmpty { words.append(word) }; word = "" }
        for character in name {
            guard character.isLetter || character.isNumber else { end(); wasLower = false; continue }
            if character.isUppercase, wasLower { end() }
            word += character.lowercased()
            wasLower = !character.isUppercase
        }
        end()
        return words
    }

    // MARK: - Hidden

    private static let hidingClasses: Set<String> = [
        "hidden", "hide", "is-hidden", "u-hidden", "d-none", "invisible", "visually-hidden", "sr-only", "screen-reader-text",
    ]

    private static func hides(_ tag: WebsiteHTML.Tag) -> String? {
        if tag["hidden"] != nil { return "attribute hidden" }
        if tag.name == "dialog", tag["open"] == nil { return "attribute open" }
        if let style = tag["style"] {
            for declaration in style.lowercased().split(separator: ";") {
                let parts = declaration.split(separator: ":").map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2, let value = parts[1].split(whereSeparator: { $0 == " " || $0 == "!" }).first else { continue }
                if (parts[0], String(value)) == ("display", "none") || (parts[0], String(value)) == ("visibility", "hidden") {
                    return "style \(parts[0]): \(value)"
                }
            }
        }
        guard let classes = tag["class"]?.lowercased().split(whereSeparator: \.isWhitespace) else { return nil }
        return classes.first { hidingClasses.contains(String($0)) }.map { "class \($0)" }
    }
}
