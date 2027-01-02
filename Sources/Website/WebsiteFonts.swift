import Foundation

/// A font of a page: what its style sheets declare, and what the pictures showed of it.
struct WebsiteFont: Codable, Equatable {
    enum Status: String, Codable {
        /// Its files are in the copy.
        case archived
        /// Declared or asked for, and no file of it could be had.
        case missing
        /// The files are there and WebKit cannot read them.
        case unusable
        /// No file on the site: the Mac has one with this name.
        case system
    }
    struct Face: Codable, Equatable { var weight: String?; var style: String?; var files: [WebsitePageDetails.Asset] }

    var family: String
    var status: Status
    /// The text of the page is written with it; nil when the page was never drawn.
    var isUsed: Bool?
    var faces: [Face] = []
}

/// One `@font-face`.
struct WebsiteFontFace {
    var family: String
    var weight: String?
    var style: String?
    var addresses: [String] = []
    /// The font is written in the style sheet itself.
    var isInside = false

    static let extensions: Set<String> = ["woff2", "woff", "ttf", "otf"]

    private static let rule = try! NSRegularExpression(pattern: #"@font-face\s*\{([^}]*)\}"#, options: [.caseInsensitive])
    private static let comment = try! NSRegularExpression(pattern: #"/\*[^*]*\*+(?:[^/*][^*]*\*+)*/"#)
    private static func field(_ name: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: #"(?:^|[;\s])"# + name + #"\s*:\s*("[^"]*"|'[^']*'|[^;]+)"#, options: [.caseInsensitive])
    }
    private static let (family, weight, style) = (field("font-family"), field("font-weight"), field("font-style"))

    static func read(_ css: String) -> [WebsiteFontFace] {
        guard css.range(of: "@font-face", options: .caseInsensitive) != nil else { return [] }
        let text = comment.stringByReplacingMatches(in: css, range: NSRange(css.startIndex..., in: css), withTemplate: " ")
        return rule.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range(at: 1), in: text) else { return nil }
            let body = String(text[range])
            func value(_ field: NSRegularExpression) -> String? {
                guard let found = field.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
                      let range = Range(found.range(at: 1), in: body) else { return nil }
                let value = body[range].trimmingCharacters(in: CharacterSet(charactersIn: "\"' \n\r\t"))
                return value.isEmpty ? nil : value
            }
            guard let name = value(family) else { return nil }
            return .init(family: name, weight: value(weight), style: value(style), addresses: WebsiteReferences.addresses(inCSS: body),
                         isInside: body.range(of: #"url\(\s*["']?data:"#, options: [.regularExpression, .caseInsensitive]) != nil)
        }
    }

    /// The first bytes say what it is, whatever the server calls it.
    static func isFont(_ start: Data) -> Bool {
        [[0x77, 0x4F, 0x46, 0x46], [0x77, 0x4F, 0x46, 0x32], [0x4F, 0x54, 0x54, 0x4F], [0, 1, 0, 0], [0x74, 0x72, 0x75, 0x65]].contains(Array(start.prefix(4)))
    }
}

extension WebsiteFont {
    /// One entry for each family, in the order of the style sheets. `hash` is nil for a file nobody has.
    static func declared(_ faces: [(face: WebsiteFontFace, base: WebsiteURL)], hash: (WebsiteURL) -> String?) -> [WebsiteFont] {
        var fonts: [WebsiteFont] = []
        for (face, base) in faces {
            let files = face.addresses.compactMap(base.resolve).map(\.secured)
                .filter { extensions.contains(($0.path as NSString).pathExtension.lowercased()) || hash($0) != nil }
                .map { WebsitePageDetails.Asset(url: $0.absolute, sha256: hash($0)) }
            let isSaved = face.isInside || files.contains { $0.sha256 != nil }
            let entry = Face(weight: face.weight, style: face.style, files: files)
            if let known = fonts.firstIndex(where: { $0.family.lowercased() == face.family.lowercased() }) {
                if isSaved { fonts[known].status = .archived }
                if !fonts[known].faces.contains(entry) { fonts[known].faces.append(entry) }
            } else {
                fonts.append(.init(family: face.family, status: isSaved ? .archived : .missing, faces: [entry]))
            }
        }
        return fonts
    }
    private static let extensions = WebsiteFontFace.extensions

    /// Adds what the pictures showed. Done on what is declared, so it can be repeated at every crawl.
    static func merge(_ declared: [WebsiteFont], used: [WebsitePageLayout.Font]) -> [WebsiteFont] {
        var fonts = declared.filter { !$0.faces.isEmpty }
        for index in fonts.indices {
            fonts[index].isUsed = false
            if fonts[index].status == .unusable { fonts[index].status = .archived }
        }
        for font in used {
            guard let known = fonts.firstIndex(where: { $0.family.lowercased() == font.family.lowercased() }) else {
                fonts.append(.init(family: font.family, status: font.state == .missing ? .missing : .system, isUsed: true))
                continue
            }
            fonts[known].isUsed = true
            // A font of the same name on this Mac does not replace the file of the site.
            if font.state != .loaded, fonts[known].status == .archived { fonts[known].status = .unusable }
            if font.state == .loaded, fonts[known].status == .missing { fonts[known].status = .system }
        }
        return fonts
    }
}
