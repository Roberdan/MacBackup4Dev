import Foundation

/// Any Squarespace site, 7.0 and 7.1. Everything here is what Squarespace itself writes in every public
/// page: nothing depends on one site or template.
struct SquarespaceAdapter: WebsiteAdapter {
    let name = "squarespace"

    private static let imageHost = "images.squarespace-cdn.com"
    private static let platformHosts: Set<String> = ["assets.squarespace.com", "static.squarespace.com", "static1.squarespace.com"]
    let assetHosts = platformHosts.union([imageHost])
    private static let json = "raw.json.txt"
    private static let contextName = "Static.SQUARESPACE_CONTEXT"

    /// Its own words first. An image on its CDN proves nothing (it may be quoted by any site); scripts and
    /// style sheets from there do, unless the page says it was made with something else.
    func recognises(_ html: WebsiteHTML, page: WebsiteURL) -> Bool {
        let generators = html.tags.filter { $0.name == "meta" && $0["name"]?.lowercased() == "generator" }.compactMap { $0["content"]?.lowercased() }
        if generators.contains(where: { $0.contains("squarespace") }) || Self.context(html) != nil { return true }
        guard generators.isEmpty else { return false }
        return html.tags.contains { tag in
            guard tag.name == "script" || (tag.name == "link" && tag.has("stylesheet", in: "rel")) else { return false }
            return (tag["src"] ?? tag["href"]).flatMap(page.resolve).map { Self.platformHosts.contains($0.authority) } ?? false
        }
    }

    // MARK: - What to ask

    /// Besides the standard ones. Only the changing part is masked.
    let volatilePatterns = [
        #""(?:_crumb|crumbToken|csrfTokenValue|sessionId|requestId|traceId)"\s*:\s*"([^"]*)""#,
        #""(?:renderedAt|renderTime|serverTime|currentTime|generatedAt)"\s*:\s*"?([^",}]*)"#,
        // An empty cart is created for every visitor.
        #""shoppingCart"\s*:\s*\{[^{}]*?"created"\s*:\s*(\d+)"#,
        #"(?:[?&]|&amp;)(?:_|cb|cachebuster|crumb)=([^&"'\s<>\\]*)"#,
        #"<!--\s*(?:rendered|generated|served)\s+(?:at|on|in|by)\s+([^>]*?)-->"#,
    ]
    /// Not the owner's settings, and different at each visit.
    private static let volatileNames: Set<String> = [
        "crumb", "_crumb", "crumbtoken", "csrf", "csrftoken", "csrftokenvalue", "nonce", "sessionid", "requestid", "traceid",
        "renderedat", "rendertime", "servertime", "currenttime", "generatedat",
    ]

    func extraFiles(for page: WebsiteURL) -> [String: WebsiteURL] {
        let mark: String = page.hasQuery ? "&" : "?"
        guard let url = WebsiteURL("\(page.absolute)\(mark)format=json") else { return [:] }
        return [Self.json: url]
    }

    /// Images are served in the size asked by `format`: the original, then the widest, then the default.
    func downloads(for file: WebsiteURL) -> [WebsiteURL] {
        guard assetHosts.contains(file.authority) else { return [file] }
        let parts = file.absolute.split(separator: "?", maxSplits: 1).map(String.init)
        let query = parts.count > 1 ? parts[1].split(separator: "&").map(String.init) : []
        let isSized = query.contains { $0.hasPrefix("format=") }
        let ext = (WebsitePageDetails.slug(file) as NSString).pathExtension.lowercased()
        let isImage = ["jpg", "jpeg", "png", "gif", "webp", "avif", "svg", "ico", "bmp", "tif", "tiff", "heic"].contains(ext)
        guard isSized || isImage || (file.authority == Self.imageHost && !WebsiteLayout.assetExtensions.contains(ext)) else { return [file] }
        let rest = query.filter { !$0.hasPrefix("format=") }
        func address(_ query: [String]) -> WebsiteURL? {
            let end: String = query.isEmpty ? "" : "?" + query.joined(separator: "&")
            return WebsiteURL(parts[0] + end)
        }
        return [address(rest + ["format=original"]), address(rest + ["format=2500w"]), address(rest)].compactMap { $0 }
    }

    /// Lists of the same items by tag, author or month. The items say all of it themselves.
    func isRepeatedView(_ page: WebsiteURL) -> Bool {
        guard page.hasQuery else { return false }
        return page.pathAndQuery.drop { $0 != "?" }.dropFirst().split(separator: "&").contains {
            ["author", "tag", "category", "month", "view", "format"].contains($0.prefix { $0 != "=" }.lowercased())
        }
    }

    // MARK: - Blocks

    func isBlock(_ tag: WebsiteHTML.Tag) -> Bool { tag.has("sqs-block", in: "class") }
    /// Names of the 7.0 templates. The general ones (`preFooter`, `footerBlocksTop`, `sidebar`) are known already.
    func region(_ tag: WebsiteHTML.Tag) -> WebsiteBlock.Region? {
        let names = [tag["id"]].compactMap { $0 } + Self.classes(tag)
        return names.contains { Self.bannerNames.contains($0.lowercased()) } ? .banner : nil
    }
    private static let bannerNames: Set<String> = ["promotedgallerywrapper", "promoted-gallery-wrapper", "banner-thumbnail-wrapper", "intro", "page-banner-wrapper"]

    func isMenuFolder(_ tag: WebsiteHTML.Tag) -> Bool {
        tag.has("folder", in: "class") || tag.has("header-nav-item--folder", in: "class")
    }

    func blocks(_ source: WebsitePageSource, in root: Int?) -> [WebsiteBlock] {
        let html = source.html
        let areas = Self.gridAreas(html.styles)
        var reader = WebsiteBlockReader(html: html, base: source.base)
        reader.platformRegion = region
        reader.imageKey = { self.downloads(for: $0)[0].absolute }
        // 7.1 sections made of items (lists, galleries) publish their content as data.
        func isDataSection(_ node: Int) -> Bool { html.tag(node)?["data-current-context"] != nil }
        reader.isPlatformBlock = { node in html.tag(node).map(isBlock) == true || isDataSection(node) }
        let plain = reader
        reader.platformBlock = { node in
            isDataSection(node) ? section(node, plain, html) : block(node, plain, source, areas)
        }
        var place = root ?? reader.root
        // Some 7.0 templates keep blocks (a banner) outside the main part.
        if root == nil, let main = place {
            let range = html.subtree(main)
            func isChrome(_ node: Int) -> Bool {
                guard let tag = html.tag(node) else { return false }
                return WebsiteBlockReader.chrome.contains(tag.name) || tag["id"] == "footer" || tag["id"] == "header"
            }
            let isOutside = html.all.contains { node -> Bool in
                guard !range.contains(node), let tag = html.tag(node), isBlock(tag) else { return false }
                return !html.ancestors(node).contains(where: isChrome)
            }
            if isOutside { place = html.first(in: html.all) { $0.name == "body" } }
        }
        return reader.blocks(in: place)
    }

    private func block(_ node: Int, _ reader: WebsiteBlockReader, _ source: WebsitePageSource, _ areas: [String: [String: String]]) -> WebsiteBlock {
        let html = source.html, tag = html.tag(node)!, range = html.subtree(node)
        let classes: [String] = Self.classes(tag)
        let content = html.first(in: range) { $0.has("sqs-block-content", in: "class") } ?? node
        var block = reader.block(Self.type(tag, classes), range, html: html.source(html.nodes[content].inner).trimmingCharacters(in: .whitespacesAndNewlines))
        block.id = tag["id"]
        block.typeCode = tag["data-block-type"]
        block.position = position(node, html, areas)

        for inner in range {
            guard let tag = html.tag(inner) else { continue }
            // The video waits in an attribute until somebody presses play.
            if let embed = tag["data-html"] {
                let frames = WebsiteReferences(WebsiteHTML(fragment: embed), base: source.base)
                for address in frames.frames + frames.resources where !block.embeds.contains(address.absolute) { block.embeds.append(address.absolute) }
            }
            if !block.settingsKnown, let text = tag["data-block-json"], case .object? = WebsiteJSONValue(Data(text.utf8)) {
                block.settings = WebsiteJSONValue(Data(text.utf8))!.removing(Self.volatileNames)
                block.settingsKnown = true
            }
        }
        addVideo(to: &block, range, html, source.base)
        // Outside a `<figure>` the caption is marked by its class.
        if block.images.count == 1, block.images[0].caption == nil,
           let caption = html.first(in: range, where: { $0.has("image-caption", in: "class") || $0.has("image-caption-wrapper", in: "class") }) {
            let text = WebsiteMarkdown.text(html, html.subtree(caption), base: source.base)
            block.images[0].caption = text.isEmpty ? nil : text
        }
        return block
    }

    /// The player waits in `data-html`, the address and the title are in the settings of the block when they are public.
    private func addVideo(to block: inout WebsiteBlock, _ range: Range<Int>, _ html: WebsiteHTML, _ base: WebsiteURL) {
        var video = block.videos?.first
        for text in range.lazy.compactMap({ html.tag($0)?["data-html"] }) where video == nil {
            let player = WebsiteHTML(fragment: text)
            video = player.all.lazy.compactMap { WebsiteBlock.video($0, player, base: base) }.first
        }
        let settings = block.settings
        if block.type == "video", let url = settings["url"].string.flatMap(base.resolve) {
            let player = video?.url
            video = video ?? .init(provider: WebsiteBlock.videoService(url), url: url.absolute)
            video!.url = url.absolute
            video!.player = player == url.absolute ? nil : player
        }
        guard var video else { return }
        func text(_ key: String) -> String? { settings[key].string.flatMap { $0.isEmpty ? nil : $0 } }
        video.title = text("title") ?? video.title
        video.provider = text("providerName") ?? video.provider
        if video.poster == nil {
            // The cover chosen by the author is an image of the block; the one of the service is in the settings.
            video.poster = block.type == "video" ? block.images.first : nil
            if video.poster == nil, let url = text("thumbnailUrl").flatMap(base.resolve) { video.poster = .init(url: url.secured.absolute) }
        }
        block.videos = [video] + (block.videos ?? []).dropFirst()
    }

    private func section(_ node: Int, _ reader: WebsiteBlockReader, _ html: WebsiteHTML) -> WebsiteBlock {
        var block = reader.block("section", html.subtree(node))
        block.id = html.tag(node)?["id"]
        block.position = position(node, html, [:])
        if let value = html.tag(node)?["data-current-context"].flatMap({ WebsiteJSONValue(Data($0.utf8)) }) {
            block.settings = value.removing(Self.volatileNames)
            block.settingsKnown = true
        }
        return block
    }

    private static func classes(_ tag: WebsiteHTML.Tag?) -> [String] {
        tag?["class"]?.split(whereSeparator: \.isWhitespace).map(String.init) ?? []
    }

    /// `sqs-block-image` → image. The newer components share one class and say their name apart.
    private static func type(_ tag: WebsiteHTML.Tag, _ classes: [String]) -> String {
        if let name = tag["data-definition-name"]?.split(separator: ".").last { return name.lowercased() }
        let own: String? = classes.first { $0.hasPrefix("sqs-block-") && $0 != "sqs-block-website-component" }
        let other: String? = classes.first { $0.hasSuffix("-block") && $0 != "sqs-block" && $0 != "fe-block" }
        let name: String? = own.map { String($0.dropFirst(10)) } ?? other.map { String($0.dropLast(6)) }
        return name == "html" ? "text" : name ?? "unknown"
    }

    private func position(_ node: Int, _ html: WebsiteHTML, _ areas: [String: [String: String]]) -> WebsiteBlock.Position? {
        var position = WebsiteBlock.Position()
        var cells: [WebsiteBlock.Position.Cell] = []
        let around = html.ancestors(node)
        func index(of child: Int, _ name: String) -> Int {
            guard let parent = html.nodes[child].parent else { return 0 }
            var index = 0, node = parent + 1
            while node < child {
                if html.tag(node)?.has(name, in: "class") == true { index += 1 }
                node = html.nodes[node].end
            }
            return index
        }
        for (depth, node) in around.enumerated() {
            guard let tag = html.tag(node) else { continue }
            if tag.has("sqs-col", in: "class") || tag.has("col", in: "class"), let row = around[(depth + 1)...].first, html.tag(row)?.has("row", in: "class") == true || html.tag(row)?.has("sqs-row", in: "class") == true {
                let name = html.tag(row)!.has("row", in: "class") ? "row" : "sqs-row"
                let span = tag["class"]?.split(whereSeparator: \.isWhitespace).lazy
                    .compactMap { $0.hasPrefix("sqs-col-") ? Int($0.dropFirst(8)) : $0.hasPrefix("span-") ? Int($0.dropFirst(5)) : nil }.first
                cells.insert(.init(row: index(of: row, name), column: index(of: node, tag.has("col", in: "class") ? "col" : "sqs-col"), span: span), at: 0)
            }
            if position.areas == nil, let name = tag["class"]?.split(whereSeparator: \.isWhitespace).first(where: { $0.hasPrefix("fe-block-") }) {
                position.areas = areas[String(name)]
            }
            if position.section == nil { position.section = tag["data-section-id"] }
        }
        if position.section == nil { position.section = html.tag(node)?["data-section-id"] }
        if !cells.isEmpty { position.grid = cells }
        return position == .init() ? nil : position
    }

    private static let areaRule = try! NSRegularExpression(pattern: #"\.(fe-block-[A-Za-z0-9_-]+)\s*\{[^{}]*?grid-area\s*:\s*([^;{}]+)"#)
    private static let screenRule = try! NSRegularExpression(pattern: #"@media\s*([^{]+)\{((?:[^{}]*\{[^{}]*\})*[^{}]*)\}"#)

    /// The free grid of 7.1: class of the block → screen → `grid-area`, as written.
    private static func gridAreas(_ styles: [String]) -> [String: [String: String]] {
        var found: [String: [String: String]] = [:]
        func read(_ css: String, screen: String) {
            for match in areaRule.matches(in: css, range: NSRange(css.startIndex..., in: css)) {
                guard let name = Range(match.range(at: 1), in: css), let area = Range(match.range(at: 2), in: css) else { continue }
                found[String(css[name]), default: [:]][screen] = css[area].split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
        }
        for css in styles where css.contains("fe-block-") {
            let all = NSRange(css.startIndex..., in: css)
            for match in screenRule.matches(in: css, range: all) {
                guard let screen = Range(match.range(at: 1), in: css), let body = Range(match.range(at: 2), in: css) else { continue }
                read(String(css[body]), screen: css[screen].split(whereSeparator: \.isWhitespace).joined(separator: " "))
            }
            read(screenRule.stringByReplacingMatches(in: css, range: all, withTemplate: " "), screen: "")
        }
        return found
    }

    // MARK: - Data

    /// The data every public page carries in a script, with or without `?format=json`.
    private static func context(_ html: WebsiteHTML) -> WebsiteJSONValue? {
        for node in html.all where html.tag(node)?.name == "script" {
            let script = html.source(html.nodes[node].inner)
            if script.contains(contextName), let value = WebsiteJSONValue(assignedTo: contextName, in: script) { return value }
        }
        return nil
    }

    private static func json(_ source: WebsitePageSource) -> WebsiteJSONValue? {
        guard let value = source.extras[json].flatMap({ WebsiteJSONValue($0) }), case .object = value else { return nil }
        return value
    }

    func normalize(_ page: inout WebsitePageDetails, source: WebsitePageSource) {
        let json = Self.json(source)
        let context = Self.context(source.html) ?? .null
        let body = source.html.tags.first { $0.name == "body" }
        let classes: [String] = Self.classes(body)
        let collection = json.flatMap { $0["collection"].isNull ? nil : $0["collection"] } ?? context["collection"]
        let typeClass: String? = classes.first { $0.hasPrefix("collection-type-") }
        let type: String? = json?["collection"]["typeName"].string ?? typeClass.map { String($0.dropFirst(16)) }
        if !collection.isNull || type != nil {
            page.collection = .init(id: collection["id"].string, type: type, title: collection["title"].string,
                                    url: collection["fullUrl"].string.flatMap(source.url.resolve)?.absolute)
        }

        let isItem = json.map { !$0["item"].isNull } ?? (!context["item"].isNull || classes.contains("view-item"))
        if let json {
            page.previous = link(json["pagination"]["prevItem"], source)
            page.next = link(json["pagination"]["nextItem"], source)
            readItem(json, &page, source)
        } else {
            let reason = source.missing[Self.json] ?? .unreadable
            page.addUnknown("raw.json", reason)
            page.itemTitle = context["item"]["title"].string
            if isItem { page.readItemLinks(source, isBlock: isBlock) }
            page.addUnknown(reason, unless: ["collection.type": type != nil, "updated": page.updated != nil, "seo": false])
            // Whether the page is an item is said by the page itself.
            if isItem {
                page.addUnknown(reason, unless: [
                    "published": page.published != nil, "author": page.author != nil, "tags": page.tags != nil,
                    "categories": page.categories != nil, "excerpt": page.excerpt != nil, "featuredImage": page.featuredImage != nil,
                ])
            }
        }
        page.addUnknownBlockSettings()
    }

    private func link(_ value: WebsiteJSONValue, _ source: WebsitePageSource) -> WebsiteBlock.Link? {
        value["fullUrl"].string.flatMap(source.url.resolve).map { .init(text: value["title"].string ?? "", url: $0.absolute) }
    }

    private func readItem(_ json: WebsiteJSONValue, _ page: inout WebsitePageDetails, _ source: WebsitePageSource) {
        let item = json["item"], collection = json["collection"]
        func markdown(_ value: WebsiteJSONValue) -> String? { value.string.map { WebsiteMarkdown.text(fragment: $0, base: source.base) } }
        let seo = item.isNull ? collection["seoData"] : item["seoData"]
        page.seoTitle = seo["seoTitle"].string
        page.seoDescription = seo["seoDescription"].string
        page.updated = Self.date((item.isNull ? collection : item)["updatedOn"]) ?? page.updated
        page.addUnknown(.missing, unless: ["collection.type": page.collection?.type != nil, "updated": page.updated != nil])

        let lists = ["items", "upcoming", "past"].flatMap { json[$0].array ?? [] } + (collection["collections"].array ?? [])
        if !lists.isEmpty {
            var seen: Set<String> = []
            page.items = lists.compactMap { $0["fullUrl"].string.flatMap(source.url.resolve)?.absolute }.filter { seen.insert($0).inserted }
        }
        guard !item.isNull else { return }
        page.itemTitle = item["title"].string
        page.published = Self.date(item["publishOn"]) ?? page.published
        page.author = item["author"]["displayName"].string ?? page.author
        page.tags = item["tags"].strings ?? page.tags
        page.categories = item["categories"].strings ?? page.categories
        page.excerpt = markdown(item["excerpt"]) ?? page.excerpt
        page.readItemLinks(source, isBlock: isBlock)
        // Without a picture the address stops at the folder.
        if let address = item["assetUrl"].string, let url = source.base.resolve(address)?.secured, !url.path.hasSuffix("/") {
            var image = WebsiteBlock.Image(url: url.absolute)
            if let size = WebsiteBlockReader.pair(item["originalSize"].string, "x") { (image.declaredWidth, image.declaredHeight) = (Int(size.0), Int(size.1)) }
            let point = item["mediaFocalPoint"]
            if let x = point["x"].number, let y = point["y"].number { image.focalPoint = .init(x: x, y: y) }
            page.featuredImage = image
        }
        page.addUnknown(.missing, unless: [
            "published": page.published != nil, "author": page.author != nil, "tags": page.tags != nil, "categories": page.categories != nil,
            "excerpt": page.excerpt != nil, "featuredImage": page.featuredImage != nil || item["assetUrl"].string != nil,
        ])
    }

    private static func date(_ value: WebsiteJSONValue) -> String? {
        if let text = value.string { return text }
        guard let milliseconds = value.number, abs(milliseconds) < 1e14 else { return nil }
        return Date(timeIntervalSince1970: (milliseconds / 1000).rounded(.down)).formatted(.iso8601)
    }

    func settings(_ source: WebsitePageSource) -> WebsiteSettings {
        var settings = WebsiteSettings(adapter: name, source)
        let json = Self.json(source), context = Self.context(source.html) ?? .null
        settings.source = json == nil ? "html" : "json"
        for key in ["website", "websiteSettings", "template", "templateId", "templateVersion", "cookieSettings"] {
            let value = json?[key] ?? .null
            let found = value.isNull ? context[key] : value
            if !found.isNull { settings.platform[key] = found.removing(Self.volatileNames) }
        }
        let known = settings.platform
        settings.title = known["website"]?["siteTitle"].string ?? settings.title
        settings.language = known["website"]?["language"].string ?? settings.language
        let cookies = known["cookieSettings"] ?? known["websiteSettings"]?["cookieSettings"] ?? .null
        if !cookies.isNull {
            settings.cookieBanner = .init(service: "Squarespace", isEnabled: cookies["isCookieBannerEnabled"].bool, settings: cookies)
        }
        let reason: WebsiteUnknown.Reason = json != nil ? .missing : source.missing[Self.json] ?? .unreadable
        for key in ["website", "websiteSettings", "template", "templateVersion"] where known[key] == nil {
            settings.unknown.append(.init(field: key, reason: reason))
        }
        for field in ["customCSS", "codeInjection", "draftPages", "passwordProtectedPages", "formNotifications", "domains", "permissions"] {
            settings.unknown.append(.init(field: field, reason: .notPublic))
        }
        return settings
    }

    func isPlatformCode(_ src: WebsiteURL?, _ code: String) -> Bool {
        if let src { return Self.platformHosts.contains(src.authority) }
        return code.contains("SQUARESPACE_CONTEXT") || code.contains("SQUARESPACE_ROLLUPS")
    }
}
