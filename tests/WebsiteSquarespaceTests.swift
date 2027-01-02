import Foundation

/// Invented pages, with the markup every Squarespace site has in public.
final class WebsiteSquarespaceTests {
    typealias Bench = WebsiteCrawlerTests.Bench
    private let withBench = WebsiteCrawlerTests().withBench

    private static let cdn = "images.squarespace-cdn.com/content/v1/abc"
    private static let robots = "User-agent: *\nDisallow: /config\nDisallow: /search\nDisallow: /*?format=*\nDisallow: /*&format=*\nDisallow: /closed"

    // MARK: - Mock sites

    /// Only the first bytes of a PNG: enough to say how large it is.
    private func png(_ width: Int, _ height: Int) -> MockSiteServer.Response {
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52])
        for value in [width, height] { data.append(contentsOf: [24, 16, 8, 0].map { UInt8(value >> $0 & 0xFF) }) }
        data.append(Data(repeating: 0, count: 16))
        return .init(headers: ["Content-Type": "image/png"], body: data)
    }

    private func context(_ version: String, _ more: String, crumb: Int) -> String {
        """
        <script>Static.SQUARESPACE_CONTEXT = {"crumb":"c\(crumb)","templateVersion":"\(version)","templateId":"t1","website":{"siteTitle":"Example","language":"it-IT"},
        "websiteSettings":{"id":"s1","csrfToken":"x\(crumb)"},"cookieSettings":{"isCookieBannerEnabled":true,"cookieBannerText":"a } \\" b"},\(more)};</script>
        """
    }

    /// Classic template: rows and columns, a blog, `?format=json`.
    private func site70(_ bench: Bench) {
        let server = bench.server, cdn = Self.cdn
        var visit = 0
        let menu = """
        <header id="header"><nav id="mainNavigation" aria-label="Main"><div class="folder"><div class="folder-toggle">About us</div><div class="subnav"><div><a href="/team">Team</a></div></div></div>
        <div><a href="/blog">Blog</a></div></nav><nav id="mobileNavigation"><div class="folder"><a href="#">About us</a><a href="/team">Team</a></div><a href="/blog">Blog</a></nav></header>
        """
        func page(_ kind: String, _ content: String, _ more: String = "\"collection\":{\"id\":\"c1\"}", head: String = "") -> (MockSiteServer.Request) -> MockSiteServer.Response {
            { [self] _ in
                visit += 1
                return .html("""
                <!doctype html><html lang="it-IT"><head><title>Page</title><script src="https://assets.squarespace.com/universal/a.js"></script>
                \(context("7", more, crumb: visit))\(head)
                <script>window.gtag=1;gtag('config','G-ABCD1234');</script><script async src="https://www.googletagmanager.com/gtm.js?id=GTM-ABC123"></script>
                <noscript><img src="https://www.facebook.com/tr?id=1234567890&ev=PageView"></noscript></head>
                <body class="view-list \(kind)" id="collection-c1">\(menu)<main>\(content)</main>
                <footer><div class="sqs-block html-block sqs-block-html" data-block-type="2" id="block-foot"><div class="sqs-block-content"><p>Via Roma 1</p></div></div></footer></body></html>
                """)
            }
        }
        server.on("example.com/", page("collection-type-page", """
        <div class="sqs-layout sqs-grid-12 columns-12"><div class="row sqs-row"><div class="col sqs-col-12 span-12"><div class="sqs-block spacer-block sqs-block-spacer" data-block-type="21" id="block-0"><div class="sqs-block-content">&nbsp;</div></div></div></div>
        <div class="row sqs-row"><div class="col sqs-col-4 span-4"><div class="sqs-block html-block sqs-block-html" data-block-type="2" id="block-1"><div class="sqs-block-content"><h2>Ciao &amp; <em>benvenuti</em></h2><p>Un <strong>testo </strong>con <a href="/team#us">un link</a>.</p><ul><li>uno<li>due</ul></div></div></div>
        <div class="col sqs-col-8 span-8"><div class="sqs-block image-block sqs-block-image" data-block-type="5" id="block-2"><div class="sqs-block-content"><figure>
        <noscript><img src="https://\(cdn)/1/foto.png" alt="Una foto"></noscript><a href="/blog"><img class="thumb-image" data-src="https://\(cdn)/1/foto.png" data-image="https://\(cdn)/1/foto.png" data-image-dimensions="2400x1600" data-image-focal-point="0.25,0.5" alt="Una foto" srcset="https://\(cdn)/1/foto.png?format=100w 100w, https://\(cdn)/1/foto.png?format=2500w 2500w"></a>
        <figcaption><p>Una <em>didascalia</em></p></figcaption></figure></div></div>
        <div class="sqs-block button-block sqs-block-button" data-block-type="53" id="block-3"><div class="sqs-block-content"><a class="sqs-block-button-element" href="/team">Scopri</a></div></div></div></div>
        <div class="sqs-block form-block sqs-block-form" data-block-type="9" id="block-4"><div class="sqs-block-content"><form method="POST" action="/submit"><input type="hidden" name="crumb" value="secret">
        <div class="form-item"><label for="e1">Email *</label><input id="e1" name="email" type="email" required placeholder="tu@example.com"></div>
        <fieldset><legend>Interessi</legend><label><input type="checkbox" name="i" value="a"> Arte</label><label><input type="checkbox" name="i" value="b"> Musica</label></fieldset>
        <label for="s">Paese</label><select id="s" name="c"><option>Italia</option><option>Francia</option></select><input type="submit" value="Invia"></form></div></div>
        <div class="sqs-block video-block sqs-block-video" data-block-type="32" data-block-json='{"url":"https://youtu.be/x","floatDir":null,"crumb":"z"}' id="block-5"><div class="sqs-block-content"><div class="sqs-video-wrapper" data-html="&lt;iframe src=&quot;//www.youtube.com/embed/x&quot;&gt;&lt;/iframe&gt;"></div></div></div>
        <div class="sqs-block form-block sqs-block-form" data-block-type="9" id="block-6"><div class="sqs-block-content"><div class="react-form"></div></div></div></div>
        """))
        server.on("example.com/team", page("collection-type-page", "<div class='sqs-block sqs-block-html' id='block-t'><div class='sqs-block-content'><p>Noi</p></div></div>"))
        server.on("example.com/blog", page("collection-type-blog", "<a href='/blog/first'>First</a><a href='/blog?tag=x'>x</a><a href='/blog?author=1'>a</a>"))
        server.on("example.com/blog/first", page("view-item collection-type-blog", "<article><h1>First</h1><div class='sqs-block sqs-block-html' id='block-p'><div class='sqs-block-content'><p>Testo</p></div></div></article>",
            "\"collection\":{\"id\":\"b1\",\"title\":\"Blog\",\"fullUrl\":\"/blog\"},\"item\":{\"title\":\"First\"}"))

        func json(_ address: String, _ body: String) {
            server.on("example.com" + address) { _ in
                visit += 1
                return .file("""
                {"website":{"siteTitle":"Example","language":"it-IT"},"websiteSettings":{"id":"s1"},"template":{"id":"t1"},"shoppingCart":{"websiteId":"w","created":\(1_600_000_000_000 + visit)},"crumb":"j\(visit)",\(body)}
                """, "application/json")
            }
        }
        json("/?format=json", "\"collection\":{\"id\":\"c1\",\"typeName\":\"page\",\"title\":\"Home\",\"fullUrl\":\"/\",\"updatedOn\":1600000000000,\"seoData\":{\"seoTitle\":\"SEO home\"}}")
        json("/team?format=json", "\"collection\":{\"id\":\"c2\",\"typeName\":\"page\",\"title\":\"Team\",\"fullUrl\":\"/team\",\"updatedOn\":1600000000000}")
        json("/blog?format=json", "\"collection\":{\"id\":\"b1\",\"typeName\":\"blog\",\"title\":\"Blog\",\"fullUrl\":\"/blog\",\"updatedOn\":1},\"items\":[{\"fullUrl\":\"/blog/unlinked\"},{\"fullUrl\":\"/blog/first\"}]")
        server.on("example.com/blog/unlinked", page("view-item", "<p>Solo nei dati</p>"))
        json("/blog/first?format=json", """
        "collection":{"id":"b1","typeName":"blog","title":"Blog","fullUrl":"/blog"},"item":{"title":"First","publishOn":1600000000123,"updatedOn":1600000060000,"tags":["a","b"],"categories":[],
        "excerpt":"<p>Un <b>sunto</b></p>","author":{"displayName":"Autore Esempio"},"assetUrl":"https://\(cdn)/2/cover.png","originalSize":"800x600","mediaFocalPoint":{"x":0.1,"y":0.9}}
        """)
        server.on(cdn + "/1/foto.png?format=original", png(2400, 1600))
        server.on(cdn + "/2/cover.png?format=original", png(640, 480))
        server.on("assets.squarespace.com/universal/a.js", .file("1", "text/javascript"))
    }

    /// Sections and free grid; the generator and no `?format=json` at all.
    private func site71(_ bench: Bench) {
        let cdn = Self.cdn
        bench.server.on("example.com/", .html("""
        <!doctype html><html lang="en"><head><meta name="generator" content="Squarespace"><meta property="og:site_name" content="Example 7.1"><title>Seven</title>
        \(context("7.1", "\"collection\":{\"id\":\"h\",\"title\":\"Home\",\"fullUrl\":\"/\"}", crumb: 1))</head><body class="tweak-x">
        <header id="header"><nav class="header-nav-list"><div class="header-nav-item header-nav-item--folder"><a class="header-nav-folder-title" href="/shop"><span>Shop</span></a><div class="header-nav-folder-content">
        <div class="header-nav-folder-item"><a href="/en">English</a></div></div></div></nav></header>
        <main id="page"><article class="sections" id="sections"><section class="page-section" data-section-id="sec1"><style>.fe-block-a1 { grid-area: 1/1/3/9; z-index:1 } @media (min-width: 768px) { .fe-x{gap:1px} .fe-block-a1 { grid-area: 2/3/4/11; } }</style>
        <div class="fluid-engine fe-x"><div class="fe-block fe-block-a1"><div class="sqs-block website-component-block sqs-block-website-component" data-definition-name="website.components.button" id="block-a1"><div class="sqs-block-content"><a class="sqs-button-element--primary" href="/shop">Buy</a></div></div></div>
        <div class="fe-block fe-block-b2"><div class="sqs-block image-block sqs-block-image" id="block-b2"><div class="sqs-block-content"><img src="https://\(cdn)/9/small.png?format=500w" srcset="https://\(cdn)/9/small.png?format=500w 500w, https://\(cdn)/9/small.png?format=1500w 1500w"><div class="image-caption-wrapper"><p>Below</p></div></div></div></div></div></section>
        <section class="page-section" data-section-id="sec2"><div class="user-items-list" data-current-context='{"userItems":[{"title":"One"}]}'><ul><li><h2>One</h2></li></ul></div></section></article></main></body></html>
        """))
        for path in ["shop", "en"] { bench.server.on("example.com/" + path, .html("<main><p>\(path)</p></main>")) }
        // The original cannot be had: the widest that can is taken.
        bench.server.on(cdn + "/9/small.png?format=2500w", png(1200, 800))
    }

    private func read<T: Decodable>(_ bench: Bench, _ type: T.Type, _ file: String) throws -> T {
        guard let value = WebsiteJSON.read(type, bench.archive.current.appendingPathComponent("site/" + file)) else { throw TestFailure.failed("no \(file)") }
        return value
    }

    private func id(_ path: String) -> String { WebsiteURL("https://example.com" + path)!.id }

    // MARK: - Recognition

    func test_detectionUsesOnlyPublicMarkers() throws {
        func isFound(_ html: String) -> Bool { SquarespaceAdapter().recognises(WebsiteHTML(Data(html.utf8)), page: WebsiteURL("https://example.org/")!) }
        for page in ["<meta name=generator content='Squarespace 7.0'>", "<script>Static.SQUARESPACE_CONTEXT = {\"a\":1};</script>",
                     "<script src='//assets.squarespace.com/universal/x.js'></script>", "<link rel=stylesheet href='https://static1.squarespace.com/static/site.css'>"] {
            try expect(isFound(page), "Squarespace: \(page)")
        }
        for page in ["<p>Static.SQUARESPACE_CONTEXT = {}</p>", "<img src='https://images.squarespace-cdn.com/a.png'>", "<a href='https://www.squarespace.com'>Squarespace</a>",
                     "<meta name=generator content='WordPress 6'><script src='https://static1.squarespace.com/w.js'></script>", "<script>// SQUARESPACE_CONTEXT</script>"] {
            try expect(!isFound(page), "not Squarespace: \(page)")
        }
    }

    func test_textBecomesMarkdown() throws {
        func markdown(_ html: String) -> String { WebsiteMarkdown.text(fragment: html, base: WebsiteURL("https://example.com/dir/")!) }
        for (html, expected) in [
            ("<h2>A &amp; b</h2><p>x<b> y </b>z<br>w</p><p>1. no</p>", "## A & b\n\nx **y** z\\\nw\n\n1\\. no"),
            ("<ol><li>a<ul><li>b</ul><li><p>c</p><p>d</p></ol>e", "1. a\n   - b\n2. c\n\n   d\n\ne"),
            ("<blockquote><p>q</p><p>r</p></blockquote><hr><pre>a\n  *b*</pre>", "> q\n>\n> r\n\n---\n\n```\na\n  *b*\n```"),
            ("<a href='x y'>l*k</a> <a href='javascript:a()'>no</a> <a href='mailto:a@example.com'>m</a>", "[l\\*k](https://example.com/dir/x%20y) no [m](mailto:a@example.com)"),
            ("<table><tr><th>a<th>b|c<tr><td>1</table>", "| a | b\\|c |\n| --- | --- |\n| 1 |  |"),
            ("<p>a<script>x</script><style>y</style></p></b></i><p><strong></strong>b<br></p>", "a\n\nb"),
            ("<b><div>a</b> b</div><p>c", "a b\n\nc"),
            ("<img src=i.png alt='a]'>", "![a\\]](https://example.com/dir/i.png)"),
        ] { try expectEqual(markdown(html), expected, html) }
        for piece in ["<b>", "<ul><li>", "<blockquote>x", "<div>x", "<table><tr><td>x", "</b><i>", "<b><div></b>", "<a href=x>y", "<a href=x><div>y"] {
            let start = Date()
            let html = WebsiteHTML(Data(String(repeating: piece, count: 20_000).utf8))
            _ = WebsiteMarkdown.text(html, html.all, base: WebsiteURL("https://example.com/")!)
            _ = GenericWebsiteAdapter().blocks(.init(url: WebsiteURL("https://example.com/")!, html: html, base: WebsiteURL("https://example.com/")!), in: nil)
            try expect(Date().timeIntervalSince(start) < 20, "\(piece) without end took \(Date().timeIntervalSince(start)) s")
        }
    }

    func test_imageSizes() throws {
        func size(_ bytes: [UInt8]) -> [Int]? { WebsiteImageSize.read(Data(bytes)).map { [$0.width, $0.height] } }
        let rest = [UInt8](repeating: 0, count: 30)
        try expectEqual(size([0xFF, 0xD8, 0xFF, 0xE1, 0, 4, 9, 9, 0xFF, 0xC2, 0, 17, 8, 2, 0, 3, 0] + rest), [768, 512], "JPEG after its notes")
        try expectEqual(size(Array("GIF89a".utf8) + [10, 0, 5, 1]), [10, 261], "GIF")
        try expectEqual(size(Array("RIFF0000WEBPVP8X".utf8) + [0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 1, 0, 9, 0, 0]), [512, 10], "WebP")
        for broken in [[], [0xFF, 0xD8], [0xFF, 0xD8, 0xFF, 0xE1, 0xFF, 0xFF] + rest, Array("<svg>".utf8) + rest] as [[UInt8]] { try expectEqual(size(broken), nil, "unknown") }
    }

    // MARK: - 7.0

    func test_classicSite() throws {
        try withBench { bench in
            bench.adapters = [SquarespaceAdapter()]
            site70(bench)
            let manifest = try bench.complete()
            try expectEqual(manifest.adapter, "squarespace", "recognised")
            try expectEqual(manifest.robots, .init(policy: .respect, ignored: 0), "robots.txt respected")
            try expectEqual(bench.statuses, ["/": "ok", "/team": "ok", "/blog": "ok", "/blog/first": "ok", "/blog/unlinked": "ok"], "pages, those only in the data too; no list by tag")

            let home = try bench.details("/")
            try expectEqual(home.blocks.map(\.id), (0...6).map { "block-\($0)" }, "every block, in order")
            try expectEqual(home.blocks.map(\.type), ["spacer", "text", "image", "button", "form", "video", "form"], "types")
            let text = home.blocks[1], picture = home.blocks[2]
            try expectEqual(text.markdown, "## Ciao & *benvenuti*\n\nUn **testo** con [un link](https://example.com/team#us).\n\n- uno\n- due", "Markdown")
            try expect(text.html.hasPrefix("<h2>Ciao &amp;"), "and the HTML as it was")
            try expectEqual(text.links, [.init(text: "un link", url: "https://example.com/team#us")], "links")
            try expectEqual(text.position, .init(grid: [.init(row: 1, column: 0, span: 4)]), "where it is")
            try expectEqual(text.typeCode, "2", "the platform's own number")
            try expectEqual(picture.position?.grid, [.init(row: 1, column: 1, span: 8)], "beside it")
            try expectEqual(picture.images.count, 1, "the copy for no scripts is the same image")
            let image = picture.images[0]
            try expectEqual([image.alt, image.caption, image.link], ["Una foto", "Una *didascalia*", "https://example.com/blog"], "what is written about it")
            try expectEqual(image.focalPoint, .init(x: 0.25, y: 0.5), "focal point")
            try expectEqual(image.resolution, .init(isConfirmed: true, width: 2400, height: 1600, from: "https://\(Self.cdn)/1/foto.png?format=original"), "full size confirmed")
            try expectEqual(bench.server.asked.filter { $0.contains("/1/foto.png") }, [Self.cdn + "/1/foto.png?format=original"], "one download for all its sizes")
            try expect(home.assets.contains { $0.url.hasSuffix("format=100w") && $0.sha256 == image.sha256 }, "every size leads to the file")
            try expect(bench.assets.first { $0.sha256 == image.sha256 }!.uses.contains(.init(page: id("/"), block: "block-2")), "the file knows its block")
            try expectEqual(home.blocks[3].buttons, [.init(text: "Scopri", url: "https://example.com/team")], "button")
            try expectEqual(home.blocks[4].form, .init(action: "https://example.com/submit", method: "POST", fields: [
                .init(type: "email", name: "email", label: "Email *", isRequired: true, placeholder: "tu@example.com"),
                .init(type: "checkbox", name: "i", label: "Interessi", options: ["Arte", "Musica"]),
                .init(type: "select", name: "c", label: "Paese", options: ["Italia", "Francia"]),
            ], submit: "Invia"), "the form a visitor sees, without its token")
            try expectEqual(bench.count("example.com/submit"), 0, "never sent")
            try expectEqual(home.blocks[5].settings, .object(["url": .string("https://youtu.be/x"), "floatDir": .null]), "settings, when the page publishes them")
            try expectEqual(home.blocks.map(\.settingsKnown), [false, false, false, false, false, true, false], "and only then")
            try expect(home.embeds.contains("https://www.youtube.com/embed/x"), "a video not yet played")
            try expectEqual(home.unknown, [.init(field: "blocks.settings", reason: .notPublic), .init(field: "blocks[6].form", reason: .script)], "what is not told")
            try expectEqual([home.collection?.type, home.seoTitle, home.updated], ["page", "SEO home", "2020-09-13T12:26:40Z"], "from the data")
            let raw = try String(contentsOf: bench.archive.current.appendingPathComponent(WebsiteLayout.page(id("/"), "page.json")), encoding: .utf8)
            try expect(raw.contains("\"settings\" : null"), "null is written, not left out")

            let post = try bench.details("/blog/first")
            try expectEqual([post.itemTitle, post.published, post.updated, post.author, post.excerpt], ["First", "2020-09-13T12:26:40Z", "2020-09-13T12:27:40Z", "Autore Esempio", "Un **sunto**"], "article")
            try expectEqual([post.tags, post.categories], [["a", "b"], []], "none is not unknown")
            try expectEqual(post.featuredImage?.resolution?.isConfirmed, false, "smaller than declared: not confirmed")
            try expectEqual(post.featuredImage?.focalPoint, .init(x: 0.1, y: 0.9), "cover")
            try expectEqual(post.unknown, [.init(field: "blocks.settings", reason: .notPublic)], "nothing else is missing")
            try expectEqual(try bench.details("/blog").items, ["https://example.com/blog/unlinked", "https://example.com/blog/first"], "order of the articles")
            try expectEqual(bench.index["https://example.com/blog/first"]?.parent, id("/blog"), "parent")
            try expectEqual(try bench.details("/blog/unlinked").unknown.first, .init(field: "raw.json", reason: .unavailable), "data that did not come")
        }
    }

    func test_siteFiles() throws {
        try withBench { bench in
            bench.adapters = [SquarespaceAdapter()]
            site70(bench)
            bench.server.on("example.com/sitemap.xml", .file("""
            <urlset><url><loc>https://example.com/team</loc><xhtml:link rel="alternate" hreflang="it" href="https://example.com/team"/><xhtml:link rel="alternate" hreflang="en" href="https://example.com/blog"/></url></urlset>
            """, "text/xml"))
            try bench.complete()
            let settings = try read(bench, WebsiteSettings.self, "settings.json")
            try expectEqual([settings.source, settings.title, settings.language], ["json", "Example", "it-IT"], "settings")
            try expectEqual(settings.platform["template"], .object(["id": .string("t1")]), "template")
            try expectEqual(settings.platform["websiteSettings"], .object(["id": .string("s1")]), "without tokens")
            try expect(settings.unknown.contains(.init(field: "customCSS", reason: .notPublic)), "the panel is not public")

            let navigation = try read(bench, WebsiteNavigation.self, "navigation.json")
            let items: [WebsiteNavigation.Item] = [
                .init(title: "About us", items: [.init(title: "Team", url: "https://example.com/team", page: id("/team"))]),
                .init(title: "Blog", url: "https://example.com/blog", page: id("/blog")),
            ]
            try expectEqual(navigation.menus, [.init(place: "header", label: "Main", items: items)], "one menu, the one for phones is the same")
            try expectEqual(navigation.order, [id("/team"), id("/blog")], "order")
            try expectEqual(bench.index["https://example.com/blog"]?.order, 1, "in the index too")
            try expectEqual(navigation.footer.map(\.markdown), ["Via Roma 1"], "footer")

            let languages = try read(bench, WebsiteLanguages.self, "languages.json")
            try expectEqual(languages.translations, [[.init(language: "en", url: "https://example.com/blog", page: id("/blog")), .init(language: "it", url: "https://example.com/team", page: id("/team"))]], "declared pairs")

            let code = try read(bench, WebsiteCode.self, "code.json")
            try expectEqual(code.analytics.map { $0.service + " " + $0.id }, ["Google Analytics 4 G-ABCD1234", "Google Tag Manager GTM-ABC123", "Meta Pixel 1234567890"], "analytics")
            try expect(code.analytics.allSatisfy(\.pages.isEveryPage), "on every page")
            try expectEqual(Set(code.scripts.map(\.kind)), [.inline, .external, .noscript], "only the code that was added")
            try expectEqual(code.scripts.count, 3, "not the platform's")
            try expectEqual(code.cookieBanners.map(\.isEnabled), [true], "cookie banner")
            try expect(code.widgets.contains { $0.service == "YouTube" && $0.pages.ids == [id("/")] }, "third parties by page")
        }
    }

    func test_unchangedPagesKeepTheirBytes() throws {
        try withBench { bench in
            bench.adapters = [SquarespaceAdapter()]
            site70(bench)
            try bench.complete()
            var before = try bench.identities()
            usleep(20_000)
            try bench.complete()
            var after = try bench.identities()
            try expect(before.removeValue(forKey: "manifest.json") != after.removeValue(forKey: "manifest.json"), "a new manifest")
            try expectEqual(after, before, "tokens and carts are not changes")
        }
    }

    // MARK: - robots.txt

    func test_robotsRespectedAndWaivedByTheOwner() throws {
        try withBench { bench in
            bench.adapters = [SquarespaceAdapter()]
            site70(bench)
            let server = bench.server
            server.on("example.com/robots.txt", .file(Self.robots + "\nCrawl-delay: 4", "text/plain"))
            server.on("example.com/team", .html("<p>Noi</p><a href=/closed>c</a><a href=/config/x>x</a><a href=/api/1>y</a>"))
            server.on("example.com/closed", .html("closed"))
            server.on("images.squarespace-cdn.com/robots.txt", .file("User-agent: *\nDisallow: /content/v1/abc/2/", "text/plain"))

            let report = try bench.crawl()
            try expect(!server.asked.contains { $0.contains("format=json") || $0.contains("/closed") }, "nothing it asks not to read")
            try expect(report.failures.allSatisfy { !$0.url.contains("json") }, "which is not a failure: \(report.failures)")
            try expectEqual(report.warnings.filter { $0.contains("robots.txt") }.count, 1, "said once")
            let post = try bench.details("/blog/first")
            try expectEqual([post.itemTitle, post.collection?.type, post.collection?.url], ["First", "blog", "https://example.com/blog"], "what the HTML says")
            let refused = Set(post.unknown.filter { $0.reason == .robots }.map(\.field))
            try expectEqual(refused, ["raw.json", "updated", "seo", "published", "author", "tags", "categories", "excerpt", "featuredImage"], "the rest is unknown, not guessed")
            try expectEqual(try read(bench, WebsiteSettings.self, "settings.json").platform["templateVersion"], .string("7"), "settings from the page")

            server.forget()
            bench.times = []
            bench.robots = .ownerOverride
            let owned = try bench.crawl()
            let manifest = bench.archive.currentManifest()!
            try expectEqual(manifest.robots?.policy, .ownerOverride, "recorded")
            try expectEqual(manifest.robots?.ignored, 7, "six pages of data and a closed page")
            try expect(owned.message.contains("robots.txt"), owned.message)
            try expectEqual(try bench.details("/blog/first").author, "Autore Esempio", "now the data is read")
            try expectEqual(bench.statuses["/closed"], "ok", "the owner's own page")
            try expect(!server.asked.contains { $0.contains("/content/v1/abc/2/") }, "the rules of another host still hold")
            try expect(zip(bench.times.dropFirst(2), bench.times.dropFirst()).allSatisfy { $0.timeIntervalSince($1).rounded() >= 4 }, "and so does the pace")
        }
    }

    // MARK: - 7.1

    func test_fluidSite() throws {
        try withBench { bench in
            bench.adapters = [SquarespaceAdapter()]
            site71(bench)
            try expectEqual(try bench.complete().adapter, "squarespace", "recognised")
            let home = try bench.details("/")
            try expectEqual(home.blocks.map(\.type), ["button", "image", "section"], "blocks and data sections")
            try expectEqual(home.blocks[0].position, .init(section: "sec1", areas: ["": "1/1/3/9", "(min-width: 768px)": "2/3/4/11"]), "place on each screen")
            try expectEqual(home.blocks[0].buttons.map(\.text), ["Buy"], "button")
            let image = home.blocks[1].images[0]
            try expectEqual([image.alt, image.caption], [nil, "Below"], "no alt is not an empty alt")
            try expectEqual(image.resolution, .init(isConfirmed: false, width: 1200, height: 800, from: "https://\(Self.cdn)/9/small.png?format=2500w"), "not the original, and it says so")
            try expectEqual(home.blocks[2].settings["userItems"].array?.count, 1, "a section that publishes its items")
            try expectEqual(home.unknown.first, .init(field: "raw.json", reason: .unavailable), "no data for this page")
            let settings = try read(bench, WebsiteSettings.self, "settings.json")
            try expectEqual([settings.source, settings.generator], ["html", "Squarespace"], "from the page")
            try expectEqual(settings.platform["templateVersion"], .string("7.1"), "version")
            let menu = try read(bench, WebsiteNavigation.self, "navigation.json").menus
            try expectEqual(menu.map { $0.items.map(\.title) + $0.items.flatMap { $0.items.map(\.title) } }, [["Shop", "English"]], "folder")
        }
    }

    // MARK: - Any other site

    func test_plainSite() throws {
        try withBench { bench in
            bench.adapters = [SquarespaceAdapter()]
            bench.server.on("example.com/", .html("""
            <html lang=en><head><title>Plain</title><link rel=alternate hreflang=en href=/><link rel=alternate hreflang=fr href=/fr>
            <script type="application/ld+json">{"@type":"BlogPosting","datePublished":"2020-01-02","author":{"name":"Example Author"},"keywords":"a, b"}</script></head>
            <body><nav><ul><li><a href=/fr>French</a><ul><li><a href=/deep/page>Deep</a></ul></ul></nav><main><h1>Title</h1>Loose <b>text</b><div><p>One</p><img src=/a.png srcset="/a.png 1x, /a-800.png 800w" alt=A></div>
            <img src="https://images.squarespace-cdn.com/quoted.png"><iframe src="https://www.youtube.com/embed/1"></iframe></main></body></html>
            """))
            bench.server.on("example.com/fr", .html("<html lang=fr><p>Bonjour</p>"))
            bench.server.on("example.com/deep/page", .html("<p>deep</p>"))
            for path in ["a.png", "a-800.png"] { bench.server.on("example.com/" + path, png(path == "a.png" ? 400 : 800, 100)) }
            try expectEqual(try bench.complete().adapter, "generic", "not Squarespace")
            try expect(!bench.server.asked.contains { $0.contains("format=") || $0.hasPrefix("images.") }, "nothing of Squarespace is asked")
            let home = try bench.details("/")
            try expectEqual(home.blocks.map(\.type), ["heading", "text", "text", "image", "image", "embed"], "blocks")
            try expectEqual(home.blocks.map(\.markdown).prefix(3), ["# Title", "Loose **text**", "One"], "text")
            try expectEqual(home.blocks[3].images[0].resolution, .init(isConfirmed: false, width: 400, height: 100, from: "https://example.com/a.png"), "size as found, never claimed full")
            try expectEqual(bench.assets.count, 2, "every size saved")
            try expectEqual([home.published, home.author], ["2020-01-02", "Example Author"], "structured data")
            try expectEqual(home.tags, ["a", "b"], "keywords")
            try expectEqual(home.unknown.map(\.field), ["collection", "updated", "categories", "excerpt", "featuredImage", "blocks.settings"], "what it does not say")
            try expectEqual(try read(bench, WebsiteLanguages.self, "languages.json").translations.first?.map(\.language), ["en", "fr"], "translations")
            let menu = try read(bench, WebsiteNavigation.self, "navigation.json").menus[0]
            try expectEqual(menu.items.map(\.title) + menu.items[0].items.map(\.title), ["French", "Deep"], "menu")
        }
    }

    // MARK: - Conditional requests

    func test_unchangedFilesAreNotSentAgain() throws {
        try withBench { bench in
            let server = bench.server, old = "Wed, 01 Jan 2020 00:00:00 GMT"
            var version = 1
            func on(_ path: String, _ type: String, _ headers: [String: String], _ body: @escaping () -> String) {
                server.on("example.com" + path) { request in
                    let same = headers["ETag"].map { request.headers["if-none-match"] == $0 } ?? (request.headers["if-modified-since"] == headers["Last-Modified"])
                    let isSame = same && !(path == "/two" && version == 2)
                    return .init(status: isSame ? 304 : 200, headers: headers.merging(["Content-Type": type]) { $1 }, body: isSame ? Data() : Data(body().utf8))
                }
            }
            on("/", "text/html", ["ETag": "W/\"home\""]) { "<title>Home</title><link rel=stylesheet href=/s.css><a href=/two>2</a><a href=/doc>d</a>" }
            on("/two", "text/html", ["Last-Modified": old]) { "<p>version \(version)</p><img src=/a.png>" }
            on("/s.css", "text/css", ["ETag": "\"css\""]) { "a{background:url(/b.png)}" }
            on("/a.png", "image/png", ["ETag": "\"a\"", "Last-Modified": old]) { "a" }
            on("/b.png", "image/png", ["ETag": "\"b\""]) { "b" }
            on("/doc", "application/pdf", ["ETag": "\"doc\""]) { "pdf" }
            on("/sitemap.xml", "text/xml", ["ETag": "\"map\""]) { "<urlset><url><loc>https://example.com/three</loc></url></urlset>" }
            server.on("example.com/three", .html("no version"))
            try bench.complete()
            try expect(server.requests.allSatisfy { $0.headers["if-none-match"] == nil && $0.headers["if-modified-since"] == nil }, "nothing to compare the first time")
            var before = try bench.identities()

            server.forget()
            let manifest = try bench.complete()
            var after = try bench.identities()
            before["manifest.json"] = nil
            after["manifest.json"] = nil
            try expectEqual(after, before, "the same files")
            try expectEqual(server.requests.filter { $0.headers["if-none-match"] != nil || $0.headers["if-modified-since"] != nil }.count, 7, "all those with a version")
            try expectEqual(bench.count("example.com/b.png"), 1, "a style sheet not sent again still leads to its files")
            try expectEqual([manifest.pages, manifest.assets], [3, 4], "nothing lost")
            try expect(!after.keys.contains { $0.contains("known") } && manifest.known?.count == 7, "versions are kept apart from the content")

            version = 2
            try bench.complete()
            try expectEqual(try bench.details("/two").blocks.first?.markdown, "version 2", "a change is seen")

            // A file damaged on this Mac is asked for whole.
            let picture = bench.archive.current.appendingPathComponent(bench.assets.first { $0.urls == ["https://example.com/a.png"] }!.path)
            try FileManager.default.removeItem(at: picture)
            try Data("x".utf8).write(to: picture)
            server.forget()
            try bench.complete()
            try expectEqual(server.requests.first { $0.path == "/a.png" }?.headers["if-none-match"], nil, "no version of a damaged file")
            try expectEqual(try Data(contentsOf: picture), Data("a".utf8), "repaired")
        }
    }
}
