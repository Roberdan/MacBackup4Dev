import Foundation

extension WebsitePageDetails {
    /// An article says so in its own fields.
    var isArticle: Bool { published != nil || social["og:type"]?.lowercased() == "article" }

    /// Author, tags, categories and the articles beside this one, from the links of the page, for the fields
    /// nothing else filled. Only in the page's own part, and outside the blocks: a block that lists other
    /// articles shows their tags, not ours.
    mutating func readItemLinks(_ source: WebsitePageSource, isBlock: (WebsiteHTML.Tag) -> Bool = { _ in false }) {
        let html = source.html, placement = WebsitePlacement(html)
        var found: (tags: [String], categories: [String], author: String?) = ([], [], nil)
        for node in html.all {
            guard let tag = html.tag(node), tag.name == "a" || tag.name == "link", let href = tag["href"], !href.hasPrefix("#"),
                  let url = source.base.resolve(href)?.secured, url.id != source.url.id else { continue }
            let around = html.ancestors(node).compactMap(html.tag)
            guard !around.contains(where: isBlock) else { continue }
            let text = tag.name == "a" ? html.plainText(html.subtree(node)) : tag["title"] ?? ""

            // These stand under the article, often outside its element. The nearest name says which one it is.
            let isMenu = around.contains { $0.name == "nav" && Self.direction($0) == nil && !WebsitePlacement.words($0["class"] ?? "").contains("pagination") }
            if !isMenu {
                let near: [WebsiteHTML.Tag] = tag.name == "link" ? [] : [tag] + around.prefix(3)
                let isPrevious: Bool? = tag.has("prev", in: "rel") ? true : tag.has("next", in: "rel") ? false : near.lazy.compactMap(Self.direction).first
                if isPrevious == true { previous = previous ?? .init(text: text, url: url.absolute) }
                if isPrevious == false { next = next ?? .init(text: text, url: url.absolute) }
            }

            guard tag.name == "a", !text.isEmpty, placement.place(node).region == .content else { continue }
            switch Self.kind(url) {
            case "tag": if !found.tags.contains(text) { found.tags.append(text) }
            case "category": if !found.categories.contains(text) { found.categories.append(text) }
            case "author": found.author = found.author ?? text
            default: if tag.has("tag", in: "rel"), !found.tags.contains(text) { found.tags.append(text) }
            }
        }
        // An empty list would say "it has none", which the links cannot prove.
        if tags == nil, !found.tags.isEmpty { tags = found.tags }
        if categories == nil, !found.categories.isEmpty { categories = found.categories }
        author = author ?? found.author
    }

    /// True towards the article before, false towards the one after.
    private static func direction(_ tag: WebsiteHTML.Tag) -> Bool? {
        guard !["body", "html"].contains(tag.name) else { return nil }
        let words = Set(WebsitePlacement.words((tag["class"] ?? "") + " " + (tag["id"] ?? "")))
        let (isPrevious, isNext) = (!words.isDisjoint(with: ["prev", "previous"]), words.contains("next"))
        return isPrevious == isNext ? nil : isPrevious
    }

    /// `?tag=x` or `/tag/x`.
    private static func kind(_ url: WebsiteURL) -> String? {
        let query = url.pathAndQuery.drop { $0 != "?" }.dropFirst().split(separator: "&").map { String($0.prefix { $0 != "=" }).lowercased() }
        let parts = url.path.lowercased().split(separator: "/").dropLast().map(String.init)
        return (query + parts).first { ["tag", "category", "author"].contains($0) }
    }
}
