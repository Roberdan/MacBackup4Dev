import Foundation

/// The articles as a WordPress export file (WXR 1.2). Experimental: written from the format as documented,
/// not tried on every WordPress. Every article is a draft, so importing it publishes nothing.
enum WebsiteWordPress {
    struct Post {
        var title: String
        var url: WebsiteURL
        var html: String
        var excerpt: String?
        var author: String?
        var date: Date?
        var tags: [String]
        var categories: [String]

        init(_ page: WebsitePageDetails, base: WebsiteURL, assets: [String: WebsiteAsset], isOwn: @escaping (WebsiteURL) -> Bool) throws {
            title = page.itemTitle ?? page.title
            url = base
            (excerpt, author) = (page.excerpt, page.author)
            date = page.published.flatMap(WebsiteWordPress.date)
            (tags, categories) = (page.tags ?? [], page.categories ?? [])
            // Pictures keep the address they had on the site, the only one an importer can use.
            let content = WebsiteHTML(fragment: "<div>" + page.blocks.map(\.html).joined(separator: "\n") + "</div>")
            let rewriter = WebsitePageRewriter(page, content, base: base, assets: assets, use: .reading,
                                               link: { isOwn($0) ? $0.localPath : nil }) { _, _, url, _ in url.absolute }
            html = String(try rewriter.page(head: "").drop { $0 == "\u{FEFF}" })
        }
    }

    /// Said by the platform, or by the page itself.
    static func isPost(_ page: WebsitePageDetails) -> Bool {
        if let type = page.collection?.type?.lowercased() { return type.hasPrefix("blog") && page.itemTitle != nil }
        return page.social["og:type"]?.lowercased() == "article"
    }

    static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        for options in [.withInternetDateTime, [.withInternetDateTime, .withFractionalSeconds], .withFullDate] as [ISO8601DateFormatter.Options] {
            formatter.formatOptions = options
            // A date with an hour written in some other way is not cut down to its day.
            if options == .withFullDate, text.count != 10 { return nil }
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    static func file(_ posts: [Post], site: WebsiteURL, title: String?) -> String {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone(identifier: "UTC")
        day.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var out = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!-- EXPERIMENTAL: drafts only, dates in UTC. Check every article before publishing. -->
        <rss version="2.0" xmlns:excerpt="http://wordpress.org/export/1.2/excerpt/" xmlns:content="http://purl.org/rss/1.0/modules/content/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:wp="http://wordpress.org/export/1.2/">
        <channel>
        <title>\(escape(title ?? site.host))</title>
        <link>\(escape(site.absolute))</link>
        <wp:wxr_version>1.2</wp:wxr_version>
        <wp:base_site_url>\(escape(site.absolute))</wp:base_site_url>

        """
        for (index, post) in posts.enumerated() {
            let name = WebsitePageDetails.slug(post.url).split(separator: "/").last.map(String.init) ?? "article-\(index + 1)"
            out += """
            <item>
            <title>\(escape(post.title))</title>
            <link>\(escape(post.url.absolute))</link>
            <guid isPermaLink="false">\(escape(post.url.absolute))</guid>
            <content:encoded>\(cdata(post.html))</content:encoded>
            <wp:post_id>\(index + 1)</wp:post_id>
            <wp:post_name>\(escape(name))</wp:post_name>
            <wp:post_type>post</wp:post_type>
            <wp:status>draft</wp:status>

            """
            if let author = post.author { out += "<dc:creator>\(cdata(author))</dc:creator>\n" }
            if let excerpt = post.excerpt { out += "<excerpt:encoded>\(cdata(excerpt))</excerpt:encoded>\n" }
            if let date = post.date.map(day.string) { out += "<wp:post_date>\(date)</wp:post_date>\n<wp:post_date_gmt>\(date)</wp:post_date_gmt>\n" }
            for (domain, names) in [("category", post.categories), ("post_tag", post.tags)] {
                for name in names {
                    out += "<category domain=\"\(domain)\" nicename=\"\(WebsiteReadableNames.safe(name, or: "name"))\">\(cdata(name))</category>\n"
                }
            }
            out += "</item>\n"
        }
        return out + "</channel>\n</rss>\n"
    }

    /// Characters XML cannot hold in any form make the whole file unreadable.
    private static func legal(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            [0x9, 0xA, 0xD].contains($0.value) || ($0.value >= 0x20 && $0.value != 0xFFFE && $0.value != 0xFFFF)
        }))
    }
    private static func escape(_ text: String) -> String {
        [("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;")].reduce(legal(text)) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }
    private static func cdata(_ text: String) -> String {
        "<![CDATA[" + legal(text).replacingOccurrences(of: "]]>", with: "]]]]><![CDATA[>") + "]]>"
    }
}
