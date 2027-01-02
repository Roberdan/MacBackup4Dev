import Foundation

/// `site/navigation.json`
struct WebsiteNavigation: Codable, Equatable {
    struct Item: Codable, Equatable {
        var title: String
        var url: String?
        /// Page id, when the page is in the copy.
        var page: String?
        var items: [Item] = []
    }
    struct Menu: Codable, Equatable { var place: String; var label: String?; var items: [Item] }

    var version = 1
    var page: String
    var menus: [Menu]
    /// Pages in the order of the menus.
    var order: [String]
    var footer: [WebsiteBlock]
}

/// `site/languages.json`. Only translations the site declares (`hreflang`): two pages that look like a
/// pair are not one.
struct WebsiteLanguages: Codable, Equatable {
    struct Version: Codable, Hashable { var language: String; var url: String; var page: String? }

    var version = 1
    var main: String?
    /// How many pages declare each language.
    var pages: [String: Int]
    var translations: [[Version]]
    var unknown: [WebsiteUnknown]
}

/// Writes what is about the whole site, from the pages in the copy. Done at the end and from the files:
/// pages carried over from the last copy count too, and the result does not depend on the order of the crawl.
struct WebsiteSummary {
    /// The part of `page.json` needed here.
    private struct Page: Decodable {
        var url: String
        var contentType: String?
        var language: String?
        var collection: WebsitePageDetails.Collection?
        var alternates: [WebsiteReferences.Alternate]
        var embeds: [String]
        var assets: [WebsitePageDetails.Asset]
        var scripts: [WebsiteScript]
    }

    private let staging: WebsiteStaging
    private let adapter: WebsiteAdapter
    private let isOwn: (WebsiteURL) -> Bool
    private var pages: [(id: String, page: Page)] = []

    static func write(to staging: WebsiteStaging, home: WebsiteURL, adapter: WebsiteAdapter,
                      isOwn: @escaping (WebsiteURL) -> Bool) throws {
        try WebsiteSummary(staging, adapter, isOwn).write(home: home)
    }

    private init(_ staging: WebsiteStaging, _ adapter: WebsiteAdapter, _ isOwn: @escaping (WebsiteURL) -> Bool) {
        (self.staging, self.adapter, self.isOwn) = (staging, adapter, isOwn)
        for record in staging.progress.pages.values.filter({ $0.status == .ok }).sorted(by: { ($0.url, $0.id) < ($1.url, $1.id) }) {
            let file = staging.archive.staging.appendingPathComponent(WebsiteLayout.page(record.id, "page.json"))
            autoreleasepool { if let page = WebsiteJSON.read(Page.self, file) { pages.append((record.id, page)) } }
        }
    }

    private func write(home: WebsiteURL) throws {
        guard let first = pages.first(where: { $0.id == home.id }) ?? pages.first, let source = try source(first.id, first.page) else { return }
        let settings = adapter.settings(source)
        let navigation = navigation(source)
        try staging.write(WebsiteJSON.encode(settings), to: "site/settings.json")
        try staging.write(WebsiteJSON.encode(navigation), to: "site/navigation.json")
        try staging.write(WebsiteJSON.encode(languages(first.page)), to: "site/languages.json")
        try staging.write(WebsiteJSON.encode(code(settings)), to: "site/code.json")
        placePages(navigation, home: home)
    }

    private func source(_ id: String, _ page: Page) throws -> WebsitePageSource? {
        guard let url = WebsiteURL(page.url) else { return nil }
        let html = WebsiteHTML(try staging.read(WebsiteLayout.page(id, WebsiteLayout.rawHTML)), contentType: page.contentType ?? "")
        var source = WebsitePageSource(url: url, html: html, base: WebsiteReferences(html, base: url).base)
        for name in adapter.extraFiles(for: url).keys {
            source.extras[name] = try? staging.read(WebsiteLayout.page(id, name))
            if source.extras[name] == nil { source.missing[name] = staging.progress.crawl.isExtraRefused == true ? .robots : .unavailable }
        }
        return source
    }

    // MARK: - Navigation

    private func navigation(_ source: WebsitePageSource) -> WebsiteNavigation {
        let html = source.html
        var menus: [WebsiteNavigation.Menu] = []
        var node = 0
        func elements(_ name: String) -> [Int] {
            var found: [Int] = []
            node = 0
            while node < html.nodes.count {
                if html.tag(node)?.name == name { found.append(node); node = html.nodes[node].end } else { node += 1 }
            }
            return found
        }
        let navs = elements("nav")
        for menu in navs.isEmpty ? elements("header") : navs {
            let place = html.ancestors(menu).lazy.compactMap { html.tag($0)?.name }.first { ["header", "footer"].contains($0) }
                ?? (html.tag(menu)?.name == "header" ? "header" : "body")
            let items = items(menu, source)
            // The menu for phones repeats the other one.
            if !items.isEmpty, !menus.contains(where: { $0.items == items }) {
                menus.append(.init(place: place, label: html.tag(menu)?["aria-label"], items: items))
            }
        }
        var order: [String] = []
        func visit(_ items: [WebsiteNavigation.Item]) {
            for item in items {
                if let page = item.page, !order.contains(page) { order.append(page) }
                visit(item.items)
            }
        }
        menus.forEach { visit($0.items) }
        // The element is of one page; the footer is of them all.
        let footer = elements("footer").flatMap { adapter.blocks(source, in: $0) }.map { block -> WebsiteBlock in
            var block = block
            block.node = nil
            return block
        }
        return .init(page: source.url.absolute, menus: menus, order: order, footer: footer)
    }

    /// The first text of an entry is its title; the links after it are what it opens.
    private func items(_ menu: Int, _ source: WebsitePageSource) -> [WebsiteNavigation.Item] {
        let html = source.html
        var flat: [(depth: Int, item: WebsiteNavigation.Item)] = []
        var open: [(end: Int, hasTitle: Bool)] = []
        func add(_ title: String, _ url: String?) {
            var depth = open.count
            if let last = open.indices.last, !open[last].hasTitle {
                open[last].hasTitle = true
                depth -= 1
            }
            let address = url.flatMap { WebsiteURL($0) }
            let page = address.flatMap { isOwn($0.secured) ? $0.id : nil }.flatMap { staging.progress.pages[$0]?.status == .ok ? $0 : nil }
            flat.append((min(depth, 7), .init(title: title, url: url, page: page)))
        }
        var node = menu + 1
        while node < html.nodes[menu].end {
            while let last = open.last, last.end <= node { open.removeLast() }
            guard let tag = html.tag(node) else {
                let text = html.plainText(node..<node + 1)
                if !text.isEmpty, open.last?.hasTitle == false { add(text, nil) }
                node += 1
                continue
            }
            if WebsiteHTML.unread.contains(tag.name) { node = html.nodes[node].end; continue }
            if tag.name == "li" || adapter.isMenuFolder(tag) { open.append((html.nodes[node].end, false)) }
            if tag.name == "a" {
                let range = html.subtree(node)
                let text = html.plainText(range)
                var title: String = text
                if title.isEmpty {
                    let alt: String? = range.lazy.compactMap { html.tag($0)?["alt"] }.first { !$0.isEmpty }
                    title = tag["aria-label"] ?? alt ?? ""
                }
                let isPlaceholder = tag["href"].map { $0.hasPrefix("#") } ?? true
                let url = isPlaceholder ? nil : WebsiteMarkdown.target(tag["href"], source.base)
                if url != nil || (!title.isEmpty && open.last?.hasTitle == false) { add(title, url) }
                node = html.nodes[node].end
                continue
            }
            node += 1
        }
        /// Eight levels at most, by construction.
        func nest(_ entries: ArraySlice<(depth: Int, item: WebsiteNavigation.Item)>) -> [WebsiteNavigation.Item] {
            var result: [WebsiteNavigation.Item] = []
            var index = entries.startIndex
            while index < entries.endIndex {
                let next = entries[(index + 1)...].firstIndex { $0.depth <= entries[index].depth } ?? entries.endIndex
                var item = entries[index].item
                item.items = nest(entries[(index + 1)..<next])
                result.append(item)
                index = next
            }
            return result
        }
        return nest(flat[...])
    }

    /// The parent is the collection the page says it belongs to; otherwise the nearest saved page above
    /// it in the address.
    private func placePages(_ navigation: WebsiteNavigation, home: WebsiteURL) {
        let order = Dictionary(navigation.order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, page) in pages {
            guard let url = WebsiteURL(page.url) else { continue }
            var parent = page.collection?.url.flatMap { WebsiteURL($0)?.id }.flatMap { $0 != id && staging.progress.pages[$0]?.status == .ok ? $0 : nil }
            var path = url.path
            while parent == nil, let slash = path.dropLast().lastIndex(of: "/"), slash > path.startIndex {
                path = String(path[..<slash])
                if let above = url.resolve(path)?.id, above != id, staging.progress.pages[above]?.status == .ok { parent = above }
            }
            staging.progress.pages[id]?.parent = parent
            staging.progress.pages[id]?.order = order[id]
        }
    }

    // MARK: - Languages

    private func languages(_ first: Page) throws -> WebsiteLanguages {
        var groups = pages.map(\.page.alternates)
        for path in try WebsiteTree.paths(in: staging.archive.staging.appendingPathComponent("site/sitemap")).sorted() {
            groups += WebsiteSitemap(try staging.read("site/sitemap/" + path)).translations
        }
        let versions = Set(groups.map { group in
            Set(group.map { alternate in
                let url = WebsiteURL(alternate.url)
                let page = url.flatMap { staging.progress.pages[$0.id]?.status == .ok ? $0.id : nil }
                return WebsiteLanguages.Version(language: alternate.language, url: url?.absolute ?? alternate.url, page: page)
            })
        }).filter { Set($0.map(\.url)).count > 1 }
        let inside: [[WebsiteLanguages.Version]] = versions.map { group in
            group.sorted { ($0.language, $0.url) < ($1.language, $1.url) }
        }
        let sorted: [[WebsiteLanguages.Version]] = inside.sorted { first, second in
            let urls: ([String], [String]) = (first.map(\.url), second.map(\.url))
            if urls.0 != urls.1 { return urls.0.lexicographicallyPrecedes(urls.1) }
            return first.map(\.language).lexicographicallyPrecedes(second.map(\.language))
        }
        var counts: [String: Int] = [:]
        for item in pages { if let language = item.page.language { counts[language, default: 0] += 1 } }
        return .init(main: first.language, pages: counts, translations: sorted,
                     unknown: sorted.isEmpty ? [.init(field: "translations", reason: .missing)] : [])
    }

    // MARK: - Code

    private func code(_ settings: WebsiteSettings) throws -> WebsiteCode {
        var result = WebsiteCode()
        func scope(_ ids: Set<String>) -> WebsiteCode.Pages {
            ids.count == pages.count ? .init(isEveryPage: true, ids: []) : .init(isEveryPage: false, ids: ids.sorted())
        }
        var users: [WebsiteScript: Set<String>] = [:]
        var hosts: [String: Set<String>] = [:]
        var styles: [String: Set<String>] = [:]
        for (id, page) in pages {
            for script in page.scripts { users[script, default: []].insert(id) }
            for url in page.embeds { if let host = WebsiteURL(url)?.host { hosts[host, default: []].insert(id) } }
            for asset in page.assets {
                if let sha256 = asset.sha256, staging.progress.assets[sha256]?.ext == "css" { styles[sha256, default: []].insert(id) }
            }
        }
        // The text of a script is read once, from the first page that has it.
        var texts: [String: String] = [:]
        for (id, page) in pages where page.scripts.contains(where: { $0.kind != .external && texts[$0.id] == nil }) {
            try autoreleasepool {
                guard let source = try source(id, page) else { return }
                for found in Self.scripts(source, adapter, isOwn) { texts[found.script.id] = texts[found.script.id] ?? found.code }
            }
        }
        var trackers: [String: (service: String, id: String, pages: Set<String>)] = [:]
        for (script, ids) in users.sorted(by: { ($0.key.id, $0.key.place) < ($1.key.id, $1.key.place) }) {
            let host = script.src.flatMap { WebsiteURL($0)?.host }
            let text = script.kind == .external ? nil : texts[script.id]
            result.scripts.append(.init(id: script.id, kind: script.kind, place: script.place, src: script.src,
                                        service: host.flatMap(WebsiteCode.service), code: text, pages: scope(ids)))
            for found in WebsiteCode.trackerIDs(in: text ?? script.src ?? "") {
                trackers["\(found.service) \(found.id)", default: (found.service, found.id, [])].pages.formUnion(ids)
            }
        }
        result.analytics = trackers.sorted { $0.key < $1.key }.map { .init(service: $1.service, id: $1.id, pages: scope($1.pages)) }
        result.cookieBanners = settings.cookieBanner.map { [$0] } ?? []
        let services = Set(hosts.keys.compactMap(WebsiteCode.cookieService))
        result.cookieBanners += services.sorted().map { .init(service: $0, isEnabled: nil, settings: nil) }
        result.widgets = hosts.sorted { $0.key < $1.key }.map { .init(host: $0, service: WebsiteCode.service($0), pages: scope($1)) }
        result.styleSheets = styles.sorted { $0.key < $1.key }.map {
            .init(sha256: $0, urls: staging.progress.assets[$0]?.urls ?? [], pages: scope($1))
        }
        result.unknown = [.init(field: "scripts.panelField", reason: .notPublic)]
        if result.cookieBanners.isEmpty { result.unknown.append(.init(field: "cookieBanners", reason: .missing)) }
        return result
    }

    static func scripts(_ source: WebsitePageSource, _ adapter: WebsiteAdapter, _ isOwn: (WebsiteURL) -> Bool) -> [(script: WebsiteScript, code: String)] {
        WebsiteCode.scripts(in: source.html, base: source.base, isOwn: isOwn,
                            isBlock: { source.html.tag($0).map(adapter.isBlock) ?? false }, isPlatform: adapter.isPlatformCode)
    }
}
