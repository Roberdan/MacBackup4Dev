import AppKit
import Foundation

/// What a page must look like once rebuilt: regions, hidden parts, fonts, videos, measures, its own style
/// sheet. Invented pages on the mock server.
final class WebsiteRebuildTests {
    private typealias Bench = WebsiteCrawlerTests.Bench
    private func withBench(_ body: (Bench) throws -> Void) throws { try WebsiteCrawlerTests().withBench(body) }

    /// Any real font: this one is on every Mac.
    private func font() throws -> Data { try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Andale Mono.ttf")) }

    private func png(_ width: Int, _ height: Int) -> MockSiteServer.Response {
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return .init(headers: ["Content-Type": "image/png"], body: image.representation(using: .png, properties: [:])!)
    }

    private func blocks(_ page: WebsitePageDetails) -> [String: WebsiteBlock] {
        Dictionary(page.blocks.map { ($0.markdown, $0) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: - From the markup

    func test_regionsAndHiddenBlocks() throws {
        func read(_ body: String, _ adapter: WebsiteAdapter = GenericWebsiteAdapter()) -> [String: WebsiteBlock] {
            let html = WebsiteHTML(Data("<html><body>\(body)</body></html>".utf8)), url = WebsiteURL("https://example.com/")!
            let found = adapter.blocks(.init(url: url, html: html, base: url), in: nil)
            return Dictionary(found.map { ($0.markdown, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let cases: [(html: String, region: WebsiteBlock.Region, hiddenBy: String?)] = [
            ("<div id=siteHeaderWrapper><p>x</p></div>", .header, nil), ("<div role=banner><p>x</p></div>", .header, nil),
            ("<div class='hero-wrapper'><p>x</p></div>", .banner, nil), ("<main><div class=banner><p>x</p></div></main>", .banner, nil),
            ("<div id=preFooterBlocks><p>x</p></div>", .preFooter, nil), ("<div class='Footer-blocks Footer-blocks--top'><div id=footerBlocksTop><p>x</p></div></div>", .footer, nil),
            ("<aside><p>x</p></aside>", .sidebar, nil), ("<main><div class='sidebar left'><p>x</p></div></main>", .sidebar, nil),
            // Names that only look like those.
            ("<main><div class=header><p>x</p></div></main>", .content, nil), ("<article><footer><p>x</p></footer></article>", .content, nil),
            ("<div class='cookie-banner has-sidebar'><p>x</p></div>", .content, nil), ("<div class=container><p>x</p></div>", .content, nil),
            ("<div hidden><section><p>x</p></section></div>", .content, "attribute hidden"), ("<p style='color:red; DISPLAY : none !important'>x</p>", .content, "style display: none"),
            ("<aside class='a visually-hidden'><p>x</p></aside>", .sidebar, "class visually-hidden"), ("<p style='display:block' class=hidden-gem>x</p>", .content, nil),
        ]
        for test in cases {
            let block = read(test.html)["x"]
            try expectEqual(block?.region, test.region, "region of \(test.html)")
            try expectEqual(block?.hiddenBy, test.hiddenBy, "hidden in \(test.html)")
            try expectEqual(block?.isHidden, test.hiddenBy != nil, "hidden in \(test.html)")
        }
        let platform = "<div id=promotedGalleryWrapper><div class='sqs-block sqs-block-html'><div class='sqs-block-content'><p>x</p></div></div></div>"
        try expectEqual(read(platform, SquarespaceAdapter())["x"]?.region, .banner, "a name of the platform")
        try expectEqual(read(platform)["x"]?.region, .content, "which nobody else uses")
    }

    func test_videosHaveTheirFields() throws {
        try withBench { bench in
            bench.adapters = [SquarespaceAdapter()]
            bench.server.on("example.com/", .html("""
            <html id=root class="js touch"><head><meta name=generator content=Squarespace></head><body id=collection-1 class="view-list  page-x"><main>
            <div class="sqs-block video-block sqs-block-video" id=v1 data-block-json='{"url":"https://youtu.be/abc","title":"Una storia","providerName":"YouTube","thumbnailUrl":"https://thumbs.example.net/vi/abc/hq.png"}'><div class=sqs-block-content>
            <div class=sqs-video-wrapper data-html="&lt;iframe src=&quot;//www.youtube.com/embed/abc&quot; title=&quot;Other&quot;&gt;&lt;/iframe&gt;"></div></div></div>
            <div class="sqs-block video-block sqs-block-video" id=v2 data-block-json='{"url":"https://vimeo.com/1","thumbnailUrl":"https://thumbs.example.net/1_640"}'><div class=sqs-block-content></div></div>
            <div class="sqs-block code-block sqs-block-code" id=v3><div class=sqs-block-content><video title=Film poster=/cover.png><source src=/film.mp4></video></div></div>
            </main></body></html>
            """))
            bench.server.on("thumbs.example.net/vi/abc/hq.png", png(8, 6))
            bench.server.on("example.com/cover.png", png(4, 3))
            bench.server.on("example.com/film.mp4", .file("film", "video/mp4"))
            try bench.complete()
            let page = try bench.details("/")
            try expectEqual([page.html, page.body], [.init(id: "root", classes: ["js", "touch"]), .init(id: "collection-1", classes: ["view-list", "page-x"])], "classes the style sheets ask for")
            guard page.blocks.count == 3, let first = page.blocks[0].videos?.first, let second = page.blocks[1].videos?.first, let third = page.blocks[2].videos?.first else {
                throw TestFailure.failed("videos: \(page.blocks.map(\.videos))")
            }
            try expectEqual([first.title, first.provider, first.url, first.player], ["Una storia", "YouTube", "https://youtu.be/abc", "https://www.youtube.com/embed/abc"], "from the settings")
            try expectEqual([first.poster?.resolution?.width, third.poster?.resolution?.width], [8, 4], "covers in the copy")
            try expectEqual([second.title, second.provider, second.url, second.poster?.url, second.poster?.sha256], [nil, "Vimeo", "https://vimeo.com/1", "https://thumbs.example.net/1_640", nil], "an address that is not plainly a picture is only written down")
            try expectEqual([third.title, third.provider, third.url], ["Film", "file", "https://example.com/film.mp4"], "a file")
            try expectEqual(bench.server.asked.filter { $0.hasPrefix("thumbs.") }, ["thumbs.example.net/robots.txt", "thumbs.example.net/vi/abc/hq.png"], "one picture, after its robots.txt")
        }
    }

    func test_articlesKnowTheirNeighbours() throws {
        try withBench { bench in
            bench.adapters = [SquarespaceAdapter()]
            func post(_ data: Bool) -> MockSiteServer.Response {
                .html("""
                <html><head><meta name=generator content=Squarespace></head><body class="view-item"><nav><a class=next href=/menu>Menu</a></nav><main><article><h1>T</h1>
                <div class="sqs-block sqs-block-summary" id=s><a href="/blog/x?tag=Altrui">Altrui</a><a href="/blog?tag=Altrui">Altrui</a></div>
                <a href="/blog?author=1">Autrice Esempio</a> <a href="/blog?tag=Uno">Uno</a> <a href="/blog?tag=Due" rel=tag>Due</a> <a href="/blog?category=News">News</a></article></main>
                <div class=item-pagination><a class="item-pagination-link item-pagination-link--next" href=/c><h2>Dopo</h2></a><div class="prev-item"><a href=/a>Prima</a></div><a class=next href="#">slide</a></div></body></html>
                """)
            }
            bench.server.on("example.com/", .html("<html><head><meta name=generator content=Squarespace></head><body><a href=/b>b</a><a href=/d>d</a></body></html>"))
            bench.server.on("example.com/b", post(false))
            bench.server.on("example.com/d", post(true))
            bench.server.on("example.com/d?format=json", .file("""
            {"item":{"title":"D","tags":["dati"],"categories":[],"author":{"displayName":"Altra"}},"pagination":{"prevItem":{"title":"Precedente","fullUrl":"/prima"}}}
            """, "application/json"))
            try bench.complete()
            let page = try bench.details("/b"), data = try bench.details("/d")
            try expectEqual([page.previous, page.next], [.init(text: "Prima", url: "https://example.com/a"), .init(text: "Dopo", url: "https://example.com/c")], "from the links")
            try expectEqual([page.tags, page.categories], [["Uno", "Due"], ["News"]], "of this article, not of those it lists")
            try expectEqual(page.author, "Autrice Esempio", "author")
            try expectEqual(data.previous, .init(text: "Precedente", url: "https://example.com/prima"), "the data of the platform come first")
            try expectEqual([data.tags, data.categories], [["dati"], []], "and \"none\" stays none")
        }
        // A list of articles has a next page, not a next article.
        try withBench { bench in
            bench.server.on("example.com/", .html("<a href=/post>p</a><a rel=next href='/?page=2'>2</a>"))
            bench.server.on("example.com/post", .html("<meta property=og:type content=article><link rel=prev href=/old><a rel='next' href=/new>New</a><a rel='category tag' href=/category/News/>News</a>"))
            try bench.complete()
            try expectEqual([try bench.details("/").next, try bench.details("/").previous], [nil, nil], "not an article")
            let page = try bench.details("/post")
            try expectEqual([page.previous?.url, page.next?.text, page.categories?.first], ["https://example.com/old", "New", "News"], "the standard links")
        }
    }

    // MARK: - Files of others

    func test_onlyFontsAreAskedToOthers() throws {
        try withBench { bench in
            let good = try font()
            bench.server.on("example.com/", .html("""
            <title>Home</title><link rel=stylesheet href=/s/site.css><link rel=stylesheet href=https://fonts.example.net/all.css>
            <style>@font-face{font-family:'Inline One';src:url(https://fonts.example.net/inline.ttf)} @font-face{font-family:Inside;src:url(data:font/woff2;base64,AA)}</style><p>x</p>
            """))
            bench.server.on("example.com/s/site.css", .file("""
            /* @font-face{font-family:Old;src:url(https://fonts.example.net/old.woff2)} */
            @font-face { font-family: "Far Away"; font-weight: 700; src: url('//fonts.example.net/far.eot?#iefix') format('eot'), url(//fonts.example.net/far.woff?v=1) format('woff'); }
            @font-face { font-family: Fake; src: url(https://fonts.example.net/fake.woff2) } @font-face { font-family: Closed; src: url(https://closed.example.net/c.woff2) }
            @font-face { font-family: Home; src: url(https://home.example.net/h.woff2) } @font-face { font-family: Kit; src: url(https://kit.example.net/l?id=1) format("woff2") }
            p { background: url(https://fonts.example.net/picture.png) }
            """, "text/css"))
            bench.server.on("fonts.example.net/far.woff?v=1", .init(headers: ["Content-Type": "application/octet-stream"], body: Data("wOFF".utf8) + good))
            bench.server.on("fonts.example.net/inline.ttf", .init(headers: ["Content-Type": "font/ttf", "ETag": "\"1\""], body: good))
            bench.server.on("fonts.example.net/fake.woff2", .html("<p>not here</p>"))
            bench.server.on("closed.example.net/robots.txt", .file("User-agent: *\nDisallow: /", "text/plain"))
            bench.server.on("closed.example.net/c.woff2", .init(body: good))
            bench.addresses["home.example.net"] = "192.168.1.10"
            let manifest = try bench.complete()
            try expect(manifest.complete, "a missing font stops nothing")
            let others = Set(bench.server.asked.filter { !$0.hasPrefix("example.com/") })
            try expectEqual(others, ["fonts.example.net/robots.txt", "fonts.example.net/far.woff?v=1", "fonts.example.net/inline.ttf", "fonts.example.net/fake.woff2", "closed.example.net/robots.txt"],
                            "fonts only, where they may be read, never in a private network")
            let page = try bench.details("/"), fonts = page.fonts ?? []
            try expectEqual(Dictionary(uniqueKeysWithValues: fonts.map { ($0.family, $0.status) }),
                            ["Inline One": .archived, "Inside": .archived, "Far Away": .archived, "Fake": .missing, "Closed": .missing, "Home": .missing, "Kit": .missing], "each family")
            let far = fonts.first { $0.family == "Far Away" }?.faces.first
            try expect(far?.weight == "700" && far?.files.count == 1 && far?.files[0].sha256 != nil, "weight and file: \(String(describing: far))")
            try expect(bench.assets.contains { $0.ext == "woff" && $0.contentType.contains("woff") }, "its kind from its name when the server does not say")
            try expect(page.embeds.contains("https://fonts.example.net/all.css") && page.embeds.contains("https://fonts.example.net/picture.png"), "the rest is only written down")

            var before = try bench.identities()
            try bench.complete()
            var after = try bench.identities()
            (before["manifest.json"], after["manifest.json"]) = (nil, nil)
            try expectEqual(after, before, "the same files at the next copy")
        }
    }

    // MARK: - Measures

    private func drawnSite(_ bench: Bench) throws {
        let cards = (1...5).map { "<article class='card item'><a href='/blog/\($0)'><img src=/p.png width=50 height=50></a><p>Articolo \($0)</p></article>" }.joined()
        bench.server.on("example.com/", .html("""
        <!doctype html><html class=wide><head><title>Home</title><link rel=stylesheet href=/site.css><link rel=stylesheet href=/print.css media=print></head><body id=home class="tone-dark">
        <header><p>Testata</p></header><div class=hero><h1>Titolo</h1></div>
        <main><div class=column><p class=intro>Testo <a href=/x>link</a></p><div class="list">\(cards)</div>
        <p class=closed>Chiuso</p><p class="only hidden">Mobile</p><p hidden>Mai</p><p class=ghost>Fantasma</p></div></main><footer><p>Fine</p></footer></body></html>
        """))
        bench.server.on("example.com/site.css", .file("""
        @import "base.css"; @font-face{font-family:Archived;src:url(https://fonts.example.net/a.ttf)} @font-face{font-family:"Lost Sans";src:url(https://fonts.example.net/lost.woff2)}
        @font-face{font-family:Unused;src:url(https://fonts.example.net/lost.woff2)}
        header{position:absolute;top:0;left:0;right:0;height:80px} .hero{height:300px;background:#123 url(/bg.png)} h1{font-family:"Lost Sans",serif}
        .tone-dark .column{width:1000px;max-width:100%;margin:0 auto;font-family:Archived,monospace} .tone-light .column{width:10px}
        .list{display:grid;grid-template-columns:repeat(3,1fr);column-gap:20px} .card{min-height:200px} .closed{display:none} .ghost{font-family:"Nobody Has This",serif}
        .intro a:hover, .absent a{color:red} .absent{color:blue} .intro::before{content:"";animation:pulse 1s} @keyframes pulse{to{opacity:1}} @keyframes never{to{opacity:0}}
        @media (max-width:600px){.list{grid-template-columns:1fr} .absent{top:0}} @supports (display:grid){.card{color:#111}}
        """, "text/css"))
        bench.server.on("example.com/base.css", .file("body{margin:0} .hidden{display:none} .unknown{margin:9px} @media (max-width:600px){.only.hidden{display:block}}", "text/css"))
        bench.server.on("example.com/print.css", .file("p{display:none}", "text/css"))
        bench.server.on("example.com/p.png", png(50, 50))
        bench.server.on("example.com/bg.png", png(10, 10))
        bench.server.on("fonts.example.net/a.ttf", .init(headers: ["Content-Type": "font/ttf"], body: try font()))
    }

    func test_layoutIsMeasuredAndExported() throws {
        try WebsiteScreenshotTests().withWebKit { try withBench { bench in
            bench.camera = { try WebsiteRenderer(folder: $0) }
            try drawnSite(bench)
            try expectEqual(try bench.complete().complete, true, "copied")
            let page = try bench.details("/")
            guard let desktop = page.layout?.desktop, let mobile = page.layout?.mobile else { throw TestFailure.failed("not measured: \(page.unknown), \(page.warnings)") }
            try expectEqual([desktop.width, mobile.width], [1440, 390], "both screens")
            try expectEqual(desktop.height, page.screenshots?.desktop?.height, "as high as its picture")
            try expectEqual(desktop.content, .init(x: 220, width: 1000), "the column of the content")
            try expectEqual(mobile.content?.width, 390, "the whole window")
            try expectEqual(desktop.header, .init(box: .init(x: 0, y: 0, width: 1440, height: 80), position: "absolute", isTransparent: true), "header")
            guard let list = desktop.lists.first, desktop.lists.count == 1 else { throw TestFailure.failed("lists: \(desktop.lists)") }
            try expectEqual([list.selector, list.item], ["div.list", "article.card.item"], "its name")
            try expectEqual([list.items, list.columns, mobile.lists.first?.columns], [5, 3, 1], "real columns")
            try expectEqual([list.itemWidth, list.gap], [320, 20], "and their size")
            let found = blocks(page)
            guard let intro = page.blocks.firstIndex(where: { $0.markdown.hasPrefix("Testo") }), let box = desktop.blocks.first(where: { $0.block == intro })?.box else { throw TestFailure.failed("no box") }
            try expectEqual([box.x, box.width], [220, 1000], "the box of a block")
            try expectEqual([found["Chiuso"]?.hiddenBy, found["Mai"]?.hiddenBy], [WebsiteBlock.notDrawn, "attribute hidden"], "hidden by the style sheet, and by the page")
            try expectEqual(found["Mobile"]?.isHidden, false, "seen on one screen: not hidden, whatever its class")
            try expectEqual(Dictionary(uniqueKeysWithValues: (page.fonts ?? []).map { ($0.family, "\($0.status) \($0.isUsed == true)") }),
                            ["Archived": "archived true", "Lost Sans": "missing true", "Unused": "missing false", "Nobody Has This": "missing true"], "fonts")

            let styles = try String(contentsOf: bench.archive.current.appendingPathComponent(WebsiteLayout.page(WebsiteURL("https://example.com/")!.id, WebsiteLayout.pageStyles)), encoding: .utf8)
            for part in [".tone-dark .column", ".intro a:hover {", ".intro::before", "@keyframes pulse", "@media (max-width: 600px)", "@supports (display:grid)", "body { margin: 0px", ".only.hidden", "Archived", "../../assets/"] {
                try expect(styles.contains(part), "«\(part)» is missing from \(styles)")
            }
            for gone in [".absent", ".tone-light", ".unknown", "never", "Unused", "file:", "scrollbar", "print"] { try expect(!styles.contains(gone), "«\(gone)» is in \(styles)") }

            var before = try bench.identities()
            try expectEqual(try bench.crawl().screenshots, .init(kept: 2), "not drawn again")
            var after = try bench.identities()
            (before["manifest.json"], after["manifest.json"]) = (nil, nil)
            try expectEqual(after, before, "measures and styles stay with the pictures")

            // From here on nobody is asked anything.
            bench.server.forget()
            let out = bench.root.appendingPathComponent("out")
            _ = try WebsiteExport.write(WebsiteCopy(bench.archive.current), .init(scope: .page("/")), to: out)
            try expectEqual(bench.server.asked, [], "silence")
            func text(_ path: String) throws -> String { try String(contentsOf: out.appendingPathComponent(path), encoding: .utf8) }
            let css = try text("pages/home/page.css")
            try expect(css.contains("url(\"../../assets/bg.png\")") && css.contains("url(\"../../assets/a.ttf\")"), "files of this folder: \(css)")
            guard let checks = WebsiteJSONValue(Data(try text("pages/home/acceptance.json").utf8)) else { throw TestFailure.failed("not JSON") }
            let layout = checks["layout"]["desktop"], height = Double(desktop.height)
            try expectEqual([layout["pageHeight"]["min"].number, layout["pageHeight"]["max"].number], [(height * 0.85).rounded(), (height * 1.15).rounded()], "height, 15%")
            try expectEqual([layout["contentWidth"]["min"].number, layout["contentWidth"]["max"].number], [900, 1100], "column, 10%")
            try expectEqual([layout["lists"].array?.first?["columns"], layout["header"]["isTransparent"]], [.int(3), .bool(true)], "columns and header")
            let words = checks["text"]["plain"].string ?? ""
            try expect(words.contains("Chiuso") && words.contains("Mobile") && !words.contains("Mai"), "what the page hides is not asked for: \(words)")
            let gaps = try text("GAPS.md")
            try expect(gaps.contains("Manca il font `Lost Sans`") && gaps.contains("Manca il font `Nobody Has This`") && !gaps.contains("`Unused`") && !gaps.contains("font `Archived`"), gaps)
            try expect(try text("REBUILD.md").contains("mostrano un font di ripiego"), "said in the guide")
        } }
    }

    /// What cannot be measured is said, and costs neither the picture nor the page.
    func test_aPageWithoutMeasuresSaysSo() throws {
        final class Blind: WebsiteCamera {
            func shoot(_ page: URL, on screen: WebsiteScreen, probe: WebsiteProbe?, isCancelled: @escaping () -> Bool) throws -> WebsiteShot {
                WebsiteShot(data: Data("\(screen)".utf8), width: 1, height: 1)
            }
        }
        try withBench { bench in
            bench.camera = { _ in Blind() }
            bench.server.on("example.com/", .html("<body><p hidden>x</p></body>"))
            try bench.complete()
            let page = try bench.details("/")
            try expectEqual(page.unknown.filter { $0.field.hasPrefix("screenshots") },
                            [.init(field: "screenshots.layout", reason: .unavailable), .init(field: "screenshots.styles", reason: .unavailable)], "said")
            try expect(page.screenshots?.shots.count == 2 && page.blocks.first?.isHidden == true, "the rest stays")
        }
    }
}
