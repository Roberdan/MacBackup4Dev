import Foundation

/// A temporary copy of an archived page that needs nothing but its own folder: every address of a
/// saved file leads to that file, what is served by others is taken out. The archive is only read.
struct WebsiteRenderCopy {
    /// Hosts of what was left out because others serve it.
    let leftOut: Set<String>
    /// Videos and sounds are not drawn: some formats make the player go and ask for more by itself.
    let hasMedia: Bool
    /// What the addresses of the page started from.
    let base: String

    static let policy = "default-src file: data: blob: 'unsafe-inline' 'unsafe-eval'; object-src 'none'; form-action 'none'; base-uri 'none'"

    /// Writes the copy in `folder`, which must exist and be on the volume of the archive.
    /// `page.assets` says which file each address is; `assets` is by hash.
    @discardableResult
    static func write(_ page: WebsitePageDetails, _ html: WebsiteHTML, assets: [String: WebsiteAsset], archive: URL,
                      to folder: URL) throws -> (index: URL, copy: WebsiteRenderCopy) {
        guard let url = WebsiteURL(page.url) else { throw WebsiteArchiveError.invalidPage(page.url) }
        var local: [String: String] = [:]
        let base = WebsiteReferences(html, base: url).base
        let rewriter = WebsitePageRewriter(page, html, base: base, assets: assets, use: .picture) { rewriter, asset, url, _ in
            if let done = local[asset.sha256] { return done }
            let ext = WebsitePageRewriter.fileExtension(asset)
            let copy = folder.appendingPathComponent("\(asset.sha256).\(ext)"), original = archive.appendingPathComponent(asset.path)
            // Before reading it: style sheets can import each other in a circle.
            local[asset.sha256] = copy.absoluteString
            if ext == "css" {
                try Data(rewriter.css(String(decoding: Data(contentsOf: original), as: UTF8.self), base: url, isStyleSheet: true).utf8).write(to: copy)
            } else if link(original.path, copy.path) != 0 {
                throw WebsiteArchiveError.system("link", errno)
            }
            return copy.absoluteString
        }
        let index = folder.appendingPathComponent("index.html")
        let head = "<meta http-equiv=\"Content-Security-Policy\" content=\"\(policy)\"><style \(WebsitePageRewriter.mark)>::-webkit-scrollbar { display: none }</style>"
        try Data(rewriter.page(head: head, marking: Set(page.blocks.compactMap(\.node))).utf8).write(to: index)
        return (index, WebsiteRenderCopy(leftOut: rewriter.leftOut, hasMedia: rewriter.hasMedia, base: base.absolute))
    }
}
