import Foundation

/// The text of a piece of a page as Markdown. The same HTML always gives the same text. What Markdown
/// cannot say (colours, columns) is left out: the HTML is saved beside it.
struct WebsiteMarkdown {
    static func text(_ html: WebsiteHTML, _ range: Range<Int>, base: WebsiteURL) -> String {
        var writer = WebsiteMarkdown(html: html, base: base)
        return writer.convert(range)
    }

    static func text(fragment: String, base: WebsiteURL) -> String {
        let html = WebsiteHTML(fragment: fragment)
        return text(html, html.all, base: base)
    }

    private enum Kind: Equatable {
        /// These collect their content before writing it; the first three stay on one line.
        case emphasis(String), link(String), heading(Int)
        case cell, item(String), quote, table, root
        /// These only separate, or count.
        case block(gap: Int), list(isOrdered: Bool)

        var isLine: Bool {
            switch self {
            case .emphasis, .link, .heading, .cell: return true
            default: return false
            }
        }
        var collects: Bool {
            switch self {
            case .block, .list: return false
            default: return true
            }
        }
    }

    private struct Frame {
        let kind: Kind
        var out = ""
        var gap = 0
        var hasSpace = false
        /// After a `<br>`: written only if something follows.
        var isBroken = false
    }

    /// Lists and quotes deeper than this are written flat: each level rewrites what it holds.
    private static let maxDepth = 8

    private let html: WebsiteHTML
    private let base: WebsiteURL
    private var frames = [Frame(kind: .root)]
    private var open: [(end: Int, kind: Kind)] = []
    private var lists: [(isOrdered: Bool, count: Int)] = []
    private var tables: [[[String]]] = []
    /// For each node read, the next block element from there on.
    private var nextBlock: [Int] = []
    private var start = 0

    private init(html: WebsiteHTML, base: WebsiteURL) {
        self.html = html
        self.base = base
    }

    private mutating func convert(_ range: Range<Int>) -> String {
        var node = range.lowerBound
        start = node
        nextBlock = Array(repeating: .max, count: range.count + 1)
        for index in range.reversed() {
            let isBlock = html.tag(index).map { WebsiteHTML.blockElements.contains($0.name) } ?? false
            nextBlock[index - start] = isBlock ? index : nextBlock[index - start + 1]
        }
        while node < range.upperBound {
            close(before: node)
            let next = html.tag(node).map { enter($0, node) } ?? node + 1
            if html.tag(node) == nil { write(html.text(node)) }
            node = next
        }
        close(before: .max)
        return frames[0].out.trimmingCharacters(in: .newlines)
    }

    /// Returns the next node to read.
    private mutating func enter(_ tag: WebsiteHTML.Tag, _ node: Int) -> Int {
        let end = html.nodes[node].end
        func isOpen(_ matches: (Kind) -> Bool) -> Bool { frames.contains { matches($0.kind) } }
        if WebsiteHTML.unread.contains(tag.name) { return end }
        switch tag.name {
        case "br": if frames.last!.kind.isLine { separate(1) } else { lineBreak() }
        case "hr": separate(2); put("---"); separate(2)
        case "strong", "b": if !holdsBlock(node), !isOpen({ $0 == .emphasis("**") }) { push(.emphasis("**"), end) }
        case "em", "i": if !holdsBlock(node), !isOpen({ $0 == .emphasis("*") }) { push(.emphasis("*"), end) }
        case "code", "kbd", "samp":
            let text = html.plainText(html.subtree(node))
            if !text.isEmpty { put(Self.fenced(text, "`")) }
            return end
        case "pre":
            let text = html.subtree(node).filter { html.tag($0) == nil }.map(html.text).joined().trimmingCharacters(in: .newlines)
            separate(2)
            if !text.isEmpty { frames.last!.kind.isLine ? put(Self.fenced(text, "`")) : put(Self.fenced("\n" + text + "\n", "```")) }
            separate(2)
            return end
        case "a":
            let isInLink = isOpen { if case .link = $0 { return true } else { return false } }
            if !isInLink, let target = Self.target(tag["href"], base) { push(.link(target), end) }
        case "img":
            if let address = WebsiteBlockReader.imageAddress(tag, base) {
                put("![\(Self.escape(tag["alt"] ?? ""))](\(Self.destination(address.absolute)))")
            }
        case "iframe": if let address = tag["src"].flatMap(base.resolve) { put("<\(address.absolute)>") }
        case "h1", "h2", "h3", "h4", "h5", "h6":
            separate(2)
            push(.heading(Int(tag.name.dropFirst())!), end)
        case "ul", "ol":
            push(.list(isOrdered: tag.name == "ol"), end)
        case "li":
            guard !lists.isEmpty, lists.count <= Self.maxDepth else {
                push(.block(gap: 1), end)
                break
            }
            lists[lists.count - 1].count += 1
            let list = lists.last!
            separate(1)
            push(.item(list.isOrdered ? "\(list.count). " : "- "), end)
        case "blockquote":
            let depth = frames.filter { $0.kind == .quote }.count
            push(depth < Self.maxDepth ? .quote : .block(gap: 2), end)
        case "table":
            // A table in a table is written as text.
            push(tables.isEmpty && !frames.last!.kind.isLine ? .table : .block(gap: 2), end)
        case "tr" where frames.last!.kind == .table: tables[tables.count - 1].append([])
        case "td", "th":
            if frames.last!.kind == .table, tables.last?.isEmpty == false { push(.cell, end) } else { push(.block(gap: 1), end) }
        default: if WebsiteHTML.blockElements.contains(tag.name) { push(.block(gap: 2), end) }
        }
        return node + 1
    }

    /// A `<b>` never closed would turn the rest of the page into one bold line.
    private func holdsBlock(_ node: Int) -> Bool { nextBlock[node - start] < html.nodes[node].end }

    // MARK: - Opening and closing

    private mutating func push(_ kind: Kind, _ end: Int) {
        switch kind {
        case .block(let gap): separate(gap)
        case .quote, .table: separate(2)
        case .list(let isOrdered):
            separate(lists.isEmpty ? 2 : 1)
            lists.append((isOrdered, 0))
        default: break
        }
        if kind == .table { tables.append([]) }
        if kind.collects { frames.append(Frame(kind: kind)) }
        open.append((end, kind))
    }

    private mutating func close(before node: Int) {
        while let last = open.last, last.end <= node {
            open.removeLast()
            switch last.kind {
            case .block(let gap): separate(gap)
            case .list:
                lists.removeLast()
                separate(lists.isEmpty ? 2 : 1)
            default: closeFrame()
            }
        }
    }

    private mutating func closeFrame() {
        let frame = frames.removeLast()
        let text = frame.out.trimmingCharacters(in: .whitespacesAndNewlines)
        switch frame.kind {
        case .emphasis(let mark):
            if !text.isEmpty { put(mark + text + mark) }
            if frame.hasSpace { frames[frames.count - 1].hasSpace = true }
        case .link(let target):
            if !text.isEmpty { put("[\(text)](\(Self.destination(target)))") }
            if frame.hasSpace { frames[frames.count - 1].hasSpace = true }
        case .heading(let level):
            if !text.isEmpty { put(String(repeating: "#", count: level) + " " + text) }
            separate(2)
        case .item(let marker):
            if !text.isEmpty {
                let indent = String(repeating: " ", count: marker.count)
                put(marker + Self.lines(text) { $0.isEmpty ? "" : indent + $0 }.dropFirst(indent.count))
            }
            separate(1)
        case .quote:
            if !text.isEmpty { put(Self.lines(text) { $0.isEmpty ? ">" : "> " + $0 }) }
            separate(2)
        case .cell: tables[tables.count - 1][tables.last!.count - 1].append(text.replacingOccurrences(of: "|", with: "\\|"))
        case .table:
            // Text outside the cells (a caption) comes first.
            if !text.isEmpty { put(text); separate(2) }
            let rows = tables.removeLast().filter { !$0.isEmpty }
            if let columns = rows.map(\.count).max() {
                var lines: [String] = rows.map { row -> String in
                    let cells: [String] = row + [String](repeating: "", count: columns - row.count)
                    return "| \(cells.joined(separator: " | ")) |"
                }
                lines.insert("|" + String(repeating: " --- |", count: columns), at: 1)
                put(lines.joined(separator: "\n"))
            }
            separate(2)
        case .root, .block, .list: break
        }
    }

    // MARK: - Writing

    private mutating func separate(_ lines: Int) {
        let last = frames.count - 1
        if frames[last].kind.isLine { frames[last].hasSpace = true } else { frames[last].gap = max(frames[last].gap, lines) }
    }

    private mutating func lineBreak() {
        let last = frames.count - 1
        if !frames[last].out.isEmpty { frames[last].isBroken = true }
    }

    /// Text already in Markdown.
    private mutating func put<S: StringProtocol>(_ text: S) {
        let last = frames.count - 1
        if frames[last].out.isEmpty {
            // A space at the start belongs before the mark: `a<b> b</b>` is `a **b**`.
            var frame = last
            while frames[last].hasSpace, frame > 0, frames[frame].kind.isLine, frames[frame].out.isEmpty {
                frame -= 1
                frames[frame].hasSpace = true
            }
        } else if frames[last].gap > 0 {
            frames[last].out += String(repeating: "\n", count: frames[last].gap)
        } else if frames[last].isBroken {
            frames[last].out += "\\\n"
        } else if frames[last].hasSpace {
            frames[last].out += " "
        }
        (frames[last].gap, frames[last].hasSpace, frames[last].isBroken) = (0, false, false)
        frames[last].out += text
    }

    private mutating func write(_ raw: String) {
        let words = raw.split(whereSeparator: \.isWhitespace)
        let last = frames.count - 1
        if raw.first?.isWhitespace == true { frames[last].hasSpace = true }
        guard !words.isEmpty else { return }
        var text = Self.escape(words.joined(separator: " "))
        if !frames[last].kind.isLine, frames[last].out.isEmpty || frames[last].gap > 0 || frames[last].isBroken { text = Self.escapeStart(text) }
        put(text)
        if raw.last?.isWhitespace == true { frames[last].hasSpace = true }
    }

    private static func lines(_ text: String, _ change: (Substring) -> String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(change).joined(separator: "\n")
    }

    static func escape(_ text: String) -> String {
        guard text.contains(where: { "\\`*_[]<".contains($0) }) else { return text }
        return text.reduce(into: "") { out, character in
            if "\\`*_[]<".contains(character) { out.append("\\") }
            out.append(character)
        }
    }

    /// What would be a title, a list or a quote only because it comes first.
    private static func escapeStart(_ text: String) -> String {
        guard let first = text.first else { return text }
        if "#+->=~|".contains(first) { return "\\" + text }
        let digits = text.prefix { $0.isASCII && $0.isNumber }
        let rest = text[digits.endIndex...]
        guard !digits.isEmpty, let mark = rest.first, mark == "." || mark == ")" else { return text }
        return digits + "\\" + rest
    }

    /// The fence is longer than any run of the same sign inside.
    private static func fenced(_ text: String, _ fence: String) -> String {
        var longest = 0, run = 0
        for character in text {
            run = character == "`" ? run + 1 : 0
            longest = max(longest, run)
        }
        let mark = String(repeating: "`", count: max(fence.count, longest + 1))
        let isTight = !text.hasPrefix("`") && !text.hasSuffix("`") || fence.count > 1
        return mark + (isTight ? text : " \(text) ") + mark
    }

    private static func destination(_ url: String) -> String {
        url.contains { " ()<>".contains($0) } ? "<\(url.replacingOccurrences(of: ">", with: "%3E"))>" : url
    }

    /// `mailto:` and `tel:` are kept; scripts are not links.
    static func target(_ href: String?, _ base: WebsiteURL) -> String? {
        guard let href = href?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty else { return nil }
        if ["mailto:", "tel:", "sms:"].contains(where: href.lowercased().hasPrefix) { return href }
        guard let url = base.resolve(href) else { return nil }
        let fragment = href.firstIndex(of: "#").map { WebsiteURL.encode(href[href.index(after: $0)...]) } ?? ""
        return fragment.isEmpty ? url.absolute : url.absolute + "#" + fragment
    }
}
