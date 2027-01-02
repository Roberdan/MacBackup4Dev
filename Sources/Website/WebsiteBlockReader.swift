import Foundation

/// Cuts a page into blocks. Works on any HTML; a platform says which elements are its own blocks,
/// and everything around them is cut in the general way, so nothing of the page is left out.
struct WebsiteBlockReader {
    let html: WebsiteHTML
    let base: WebsiteURL
    var isPlatformBlock: (Int) -> Bool = { _ in false }
    var platformBlock: (Int) -> WebsiteBlock? = { _ in nil }
    /// The parts of a page by the names only the platform uses.
    var platformRegion: (WebsiteHTML.Tag) -> WebsiteBlock.Region? = { _ in nil }
    /// Addresses of one image in several sizes give the same key.
    var imageKey: (WebsiteURL) -> String = { $0.absolute }

    /// Each of these is a block on its own.
    private static let units: [String: String] = [
        "h1": "heading", "h2": "heading", "h3": "heading", "h4": "heading", "h5": "heading", "h6": "heading",
        "p": "text", "ul": "list", "ol": "list", "dl": "list", "table": "table", "blockquote": "quote", "pre": "code",
        "figure": "image", "picture": "image", "img": "image", "form": "form", "iframe": "embed", "object": "embed", "embed": "embed",
        "video": "video", "audio": "audio", "details": "accordion", "hr": "line",
    ]
    static let chrome: Set<String> = ["header", "footer", "nav"]

    /// The part of the page that is its own: `<main>`, otherwise the only article, otherwise everything.
    var root: Int? {
        if let main = html.first(in: html.all, where: { $0.name == "main" || $0["role"] == "main" }) { return main }
        let articles = html.all.filter { html.tag($0)?.name == "article" }
        if articles.count == 1 { return articles[0] }
        return html.first(in: html.all) { $0.name == "body" }
    }

    /// Without a root the page is a fragment.
    func blocks(in root: Int?) -> [WebsiteBlock] {
        // The header of a page is the site's; the header inside an article is the article's.
        let isWholePage = root.map { html.tag($0)?.name == "body" } ?? true
        let range = root.map { ($0 + 1)..<html.nodes[$0].end } ?? html.all
        let holdsBlocks = self.holdsBlocks(range)
        let placement = WebsitePlacement(html, platform: platformRegion)
        var found: [WebsiteBlock] = []
        /// Text and inline elements side by side are one block.
        var run: Range<Int>?
        func endRun() {
            if let nodes = run { add(block("text", nodes), nodes.lowerBound, element: onlyElement(nodes)) }
            run = nil
        }
        func add(_ block: WebsiteBlock, _ node: Int, element: Int?, isPlatform: Bool = false) {
            let hasContent = !block.markdown.isEmpty || !block.images.isEmpty || !block.embeds.isEmpty || block.form != nil
            guard isPlatform || hasContent || ["video", "audio"].contains(block.type) else { return }
            var block = block
            let place = placement.place(node)
            (block.node, block.region, block.isHidden, block.hiddenBy) = (element, place.region, place.hiddenBy != nil, place.hiddenBy)
            found.append(block)
        }
        var node = range.lowerBound
        while node < range.upperBound {
            let end = html.nodes[node].end
            guard let tag = html.tag(node) else {
                if run.map({ html.nodes[$0.lowerBound].parent == html.nodes[node].parent }) != true { endRun() }
                run = (run?.lowerBound ?? node)..<end
                node = end
                continue
            }
            if WebsiteHTML.unread.contains(tag.name) || (Self.chrome.contains(tag.name) && (isWholePage || tag.name == "nav")) {
                endRun()
                node = end
            } else if isPlatformBlock(node), let block = platformBlock(node) {
                endRun()
                add(block, node, element: node, isPlatform: true)
                node = end
            } else if let type = Self.units[tag.name] {
                endRun()
                add(block(type, node..<end), node, element: node)
                node = end
            } else if holdsBlocks[node - range.lowerBound] {
                endRun()
                node += 1
            } else if WebsiteHTML.blockElements.contains(tag.name) {
                endRun()
                add(block("text", node..<end), node, element: node)
                node = end
            } else {
                if run.map({ html.nodes[$0.lowerBound].parent == html.nodes[node].parent }) != true { endRun() }
                run = (run?.lowerBound ?? node)..<end
                node = end
            }
        }
        endRun()
        return found
    }

    /// The element that is a whole run: loose text has none to be measured.
    private func onlyElement(_ nodes: Range<Int>) -> Int? {
        var found: Int?, node = nodes.lowerBound
        while node < nodes.upperBound {
            if let tag = html.tag(node) {
                // In a page without `<body>` the title is among the text, and is drawn nowhere.
                guard found == nil, tag.name != "title" else { return nil }
                found = node
            } else if html.text(node).contains(where: { !$0.isWhitespace }) { return nil }
            node = html.nodes[node].end
        }
        return found
    }

    /// For each element, whether there is a block somewhere inside it.
    private func holdsBlocks(_ range: Range<Int>) -> [Bool] {
        var holds = [Bool](repeating: false, count: range.count)
        for node in range.reversed() {
            guard let tag = html.tag(node), let parent = html.nodes[node].parent, range.contains(parent) else { continue }
            let isBlock = WebsiteHTML.blockElements.contains(tag.name) || Self.units[tag.name] != nil || isPlatformBlock(node)
            if isBlock || holds[node - range.lowerBound] { holds[parent - range.lowerBound] = true }
        }
        return holds
    }

    // MARK: - One block

    func block(_ type: String, _ nodes: Range<Int>, html source: String? = nil) -> WebsiteBlock {
        let bytes = html.nodes[nodes.lowerBound].outer.lowerBound..<nodes.reduce(0) { max($0, html.nodes[$1].outer.upperBound) }
        var block = WebsiteBlock(type: type, html: source ?? html.source(bytes).trimmingCharacters(in: .whitespacesAndNewlines),
                                 markdown: WebsiteMarkdown.text(html, nodes, base: base))
        for node in nodes {
            guard let tag = html.tag(node) else { continue }
            if let video = WebsiteBlock.video(node, html, base: base), block.videos?.contains(where: { $0.url == video.url }) != true {
                block.videos = (block.videos ?? []) + [video]
            }
            switch tag.name {
            case "a":
                guard let target = WebsiteMarkdown.target(tag["href"], base) else { continue }
                let link = WebsiteBlock.Link(text: label(node), url: target)
                block.links.append(link)
                if Self.isButton(tag) { block.buttons.append(link) }
            case "iframe", "embed", "object", "frame":
                if let address = (tag["src"] ?? tag["data-src"] ?? tag["data"]).flatMap(base.resolve) { block.embeds.append(address.absolute) }
            case "form": block.form = block.form ?? form(node)
            default: break
            }
        }
        block.images = images(nodes)
        return block
    }

    private func label(_ node: Int) -> String {
        // Links nested by mistake would each be read to the end of the page.
        let range = html.subtree(node).prefix(2000)
        let text = html.plainText(range)
        if !text.isEmpty { return text }
        if let label = html.tag(node)?["aria-label"] { return label }
        return range.lazy.compactMap { html.tag($0)?["alt"] }.first { !$0.isEmpty } ?? ""
    }

    private static func isButton(_ tag: WebsiteHTML.Tag) -> Bool {
        if tag["role"] == "button" { return true }
        let classes = tag["class"]?.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "_" }) ?? []
        return classes.contains("button") || classes.contains("btn")
    }

    // MARK: - Images

    /// Lazy images keep the real address beside `src`, which holds a placeholder.
    static func imageAddress(_ tag: WebsiteHTML.Tag, _ base: WebsiteURL) -> WebsiteURL? {
        let widest = [tag["srcset"], tag["data-srcset"]].compactMap { $0 }.flatMap(WebsiteReferences.candidates).max { ($0.width ?? 0) < ($1.width ?? 0) }
        for text in [tag["data-src"], tag["data-image"], tag["src"], widest?.address] {
            if let text, !text.isEmpty, let url = base.resolve(text) { return url.secured }
        }
        return nil
    }

    /// The copy for readers without scripts (`<noscript>`) is the same image.
    private func images(_ nodes: Range<Int>) -> [WebsiteBlock.Image] {
        var found: [WebsiteBlock.Image] = []
        var positions: [String: Int] = [:]
        /// Found only in a `<noscript>` so far.
        var copies: Set<String> = []
        for node in nodes {
            guard let tag = html.tag(node), tag.name == "img", let address = Self.imageAddress(tag, base) else { continue }
            let around = html.ancestors(node)
            var image = WebsiteBlock.Image(url: address.absolute, alt: tag["alt"])
            let siblings = around.first.flatMap { html.tag($0)?.name == "picture" ? html.subtree($0) : nil } ?? node..<node + 1
            image.largestSrcset = siblings.compactMap(html.tag).flatMap { [$0["srcset"], $0["data-srcset"]] }.compactMap { $0 }
                .flatMap(WebsiteReferences.candidates).compactMap(\.width).max()
            if let size = Self.pair(tag["data-image-dimensions"], "x") { (image.declaredWidth, image.declaredHeight) = (Int(size.0), Int(size.1)) }
            image.focalPoint = Self.pair(tag["data-image-focal-point"], ",").map { .init(x: $0.0, y: $0.1) }
            if let figure = around.first(where: { html.tag($0)?.name == "figure" }),
               let caption = html.first(in: html.subtree(figure), where: { $0.name == "figcaption" }) {
                let text = WebsiteMarkdown.text(html, html.subtree(caption), base: base)
                image.caption = text.isEmpty ? nil : text
            }
            image.link = around.prefix(8).lazy.compactMap { html.tag($0) }.first { $0.name == "a" }.flatMap { WebsiteMarkdown.target($0["href"], base) }
            let isCopy = around.contains { html.tag($0)?.name == "noscript" }
            let key = imageKey(address)
            if let known = positions[key], isCopy || copies.contains(key) {
                let (best, other) = isCopy ? (found[known], image) : (image, found[known])
                found[known] = best
                found[known].alt = best.alt ?? other.alt
                found[known].caption = best.caption ?? other.caption
                found[known].link = best.link ?? other.link
                found[known].largestSrcset = best.largestSrcset ?? other.largestSrcset
                if !isCopy { copies.remove(key) }
                continue
            }
            if isCopy { copies.insert(key) }
            positions[key] = found.count
            found.append(image)
        }
        return found
    }

    static func pair(_ text: String?, _ separator: Character) -> (Double, Double)? {
        let parts = text?.split(separator: separator).compactMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? []
        guard parts.count == 2, parts.allSatisfy({ $0.isFinite && abs($0) < 1e6 }) else { return nil }
        return (parts[0], parts[1])
    }

    // MARK: - Forms

    /// As a visitor sees it: hidden fields hold tokens, not questions.
    private func form(_ node: Int) -> WebsiteBlock.Form {
        let range = html.subtree(node), tag = html.tag(node)!
        var form = WebsiteBlock.Form(action: tag["action"].flatMap(base.resolve)?.absolute, method: tag["method"]?.uppercased())
        var labels: [String: String] = [:]
        for label in range {
            guard let tag = html.tag(label), tag.name == "label", let target = tag["for"] else { continue }
            labels[target] = labels[target] ?? html.plainText(html.subtree(label))
        }
        func words(_ node: Int, _ tag: WebsiteHTML.Tag) -> String? {
            var near: String? = tag["id"].flatMap { labels[$0] }
            if near == nil, let label = html.ancestors(node).prefix(8).first(where: { html.tag($0)?.name == "label" }) {
                near = html.plainText(html.subtree(label))
            }
            near = near ?? tag["aria-label"]
            return near?.isEmpty == false ? near : nil
        }
        var choices: [String: Int] = [:]
        for node in range {
            guard let tag = html.tag(node), ["input", "select", "textarea", "button"].contains(tag.name) else { continue }
            let type = tag.name == "input" ? tag["type"]?.lowercased() ?? "text" : tag.name
            if type == "submit" || (type == "button" && tag.name == "button" && ["submit", nil].contains(tag["type"]?.lowercased())) {
                let text = tag["value"] ?? html.plainText(html.subtree(node))
                form.submit = form.submit ?? (text.isEmpty ? nil : text)
                continue
            }
            guard !["hidden", "button", "image", "reset"].contains(type) else { continue }
            var field = WebsiteBlock.Form.Field(type: type, name: tag["name"], label: words(node, tag))
            field.isRequired = tag["required"] != nil || tag["aria-required"] == "true"
            field.placeholder = tag["placeholder"]
            if type == "select" {
                field.options = html.subtree(node).filter { html.tag($0)?.name == "option" }.map { html.plainText(html.subtree($0)) }
            }
            if type == "radio" || type == "checkbox" {
                let option = field.label ?? tag["value"] ?? ""
                // Choices with one name are one question, and its text is the legend.
                if let name = field.name, let known = choices[name] {
                    form.fields[known].options?.append(option)
                    continue
                }
                if let name = field.name { choices[name] = form.fields.count }
                field.options = [option]
                let set = html.ancestors(node).prefix(16).first { html.tag($0)?.name == "fieldset" }
                field.label = set.flatMap { html.first(in: html.subtree($0)) { $0.name == "legend" } }.map { html.plainText(html.subtree($0)) } ?? field.label
            }
            form.fields.append(field)
        }
        return form
    }
}

/// Width and height from the first bytes of a picture. Read by hand: what comes from a website is not
/// given to a decoder just to learn its size.
enum WebsiteImageSize {
    static func read(_ data: Data) -> (width: Int, height: Int)? {
        let bytes = [UInt8](data)
        func big(_ at: Int, _ count: Int) -> Int { bytes[at..<at + count].reduce(0) { $0 << 8 | Int($1) } }
        func little(_ at: Int, _ count: Int) -> Int { bytes[at..<at + count].reversed().reduce(0) { $0 << 8 | Int($1) } }
        func starts(_ text: String, at: Int = 0) -> Bool { bytes.count >= at + text.utf8.count && bytes[at...].starts(with: text.utf8) }
        guard bytes.count >= 30 || (bytes.count >= 10 && starts("GIF8")) else { return nil }
        if starts("PNG", at: 1) { return (big(16, 4), big(20, 4)) }
        if starts("GIF8") { return (little(6, 2), little(8, 2)) }
        if starts("RIFF"), starts("WEBP", at: 8) {
            if starts("VP8X", at: 12) { return (little(24, 3) + 1, little(27, 3) + 1) }
            if starts("VP8L", at: 12) {
                let bits = little(21, 4)
                return (bits & 0x3FFF + 1, bits >> 14 & 0x3FFF + 1)
            }
            return starts("VP8 ", at: 12) ? (little(26, 2) & 0x3FFF, little(28, 2) & 0x3FFF) : nil
        }
        guard bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
        var index = 2
        while index + 9 < bytes.count {
            guard bytes[index] == 0xFF else { return nil }
            let marker = bytes[index + 1]
            if marker == 0xFF { index += 1; continue }
            if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) { return (big(index + 7, 2), big(index + 5, 2)) }
            index += 2 + big(index + 2, 2)
        }
        return nil
    }
}
