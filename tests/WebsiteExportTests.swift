import Darwin
import Foundation

/// The rebuild export and the offline preview, on a copy made by the real crawler from the mock server.
/// After the copy nobody may ask the server anything.
final class WebsiteExportTests {
    private struct Camera: WebsiteCamera {
        func shoot(_ page: URL, on screen: WebsiteScreen, probe: WebsiteProbe?, isCancelled: @escaping () -> Bool) throws -> WebsiteShot {
            let layout = WebsitePageLayout.Screen(width: Int(screen.size.width), height: 3000)
            return WebsiteShot(data: Data("picture \(screen)".utf8), width: Int(screen.size.width), height: 3000, layout: layout, styles: "p { }")
        }
    }

    private final class Desk {
        let bench: WebsiteCrawlerTests.Bench
        let box: SafetyTests.Sandbox
        let config: URL
        var isStopped: () -> Bool = { false }

        init(_ bench: WebsiteCrawlerTests.Bench) throws {
            self.bench = bench
            box = try SafetyTests().makeSandbox()
            config = box.root.appendingPathComponent("config.toml")
            try SafetyTests().write("text", to: box.home + "/data/file.txt")
            var settings = SafetyTests().config(box, sources: ["data"])
            settings.websites = [.init(name: "demo", url: "https://example.com")]
            try settings.save(to: config)
        }

        func attempt(_ arguments: [String], say: ((String) -> Void)? = nil) -> (text: String, error: Error?) {
            var lines: [String] = []
            var command = WebsiteCommand(config: config, home: box.home, destination: { [box] in URL(fileURLWithPath: box.dest) })
            command.environment = .init(boundary: bench.boundary, gate: WebsiteSwapGate(backupIsRunning: { false }, wait: { _ in }),
                                        camera: { _ in Camera() }, isCancelled: { [unowned self] in isStopped() }, version: "9.9")
            command.keepAwake = { _ in {} }
            command.say = { lines.append($0); say?($0) }
            command.notify = { _, _ in }
            do { try command.run(arguments) } catch { return ((lines + [error.localizedDescription]).joined(separator: "\n"), error) }
            return (lines.joined(separator: "\n"), nil)
        }

        @discardableResult
        func run(_ arguments: String...) throws -> String {
            let (text, error) = attempt(arguments)
            if let error { throw error }
            return text
        }

        func refusal(_ arguments: String...) throws -> String {
            let (text, error) = attempt(arguments)
            try expect(error != nil, "accepted: \(arguments)")
            return text
        }

        var archive: WebsiteArchive {
            get throws { try WebsiteArchive(siteID: WebsiteURL("https://example.com/")!.id, root: WebsiteArchive.root(home: box.home)) }
        }
        var out: URL { box.root.appendingPathComponent("out") }

        /// Copies the site, then forgets what was asked.
        func backup() throws {
            try run("backup", "demo")
            bench.server.forget()
            bench.times = []
        }
        func expectSilence() throws {
            try expect(bench.server.asked.isEmpty && bench.times.isEmpty, "the site was asked: \(bench.server.asked)")
        }
        func text(_ path: String) throws -> String { try String(contentsOf: out.appendingPathComponent(path), encoding: .utf8) }
        func json(_ path: String) throws -> WebsiteJSONValue {
            guard let value = WebsiteJSONValue(try Data(contentsOf: out.appendingPathComponent(path))) else { throw TestFailure.failed("not JSON: \(path)") }
            return value
        }
        func names(_ path: String) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: out.appendingPathComponent(path).path).sorted() }
        func snapshot() throws -> URL {
            let result = try SafetyTests().runEngine(Config.load(from: config), box)
            try expect(result.manifest.complete, "complete: \(result.manifest.incompleteReasons)")
            return result.snapshot
        }
    }

    /// A page of each kind; three addresses that read the same; one picture nobody can have.
    private func withDesk(_ body: (Desk) throws -> Void) throws {
        try WebsiteCrawlerTests().withBench { bench in
            func page(_ title: String, _ content: String, head: String = "") -> MockSiteServer.Response {
                .html("""
                <!doctype html><html lang="it"><head><title>\(title)</title><link rel="stylesheet" href="/s/main.css"><link rel="icon" href="/s/icon.png">\(head)
                <script src="https://tracker.example.net/t.js"></script><script>gtag('config','G-ABCD1234')</script><script src="/s/app.js"></script></head>
                <body onload="go()"><nav><a href="/">Home</a><a href="/blog">Blog</a></nav><main>\(content)</main></body></html>
                """)
            }
            func on(_ path: String, _ response: MockSiteServer.Response) { bench.server.on("example.com" + path, response) }
            on("/", page("Home", """
            <h1>Ciao  &amp; <em>benvenuti</em></h1><p>Testo con <a href="/blog/first#top">un articolo</a>, <a href="https://other.example.org/x">altrove</a>, <a href="mailto:a@example.com">posta</a>
            e <a href="/s/doc.pdf">un documento</a>.</p><h2>Due</h2><img src="/downloads/Foto%20Grande.png" alt="Una foto"><img src="/downloads/deco.png"><img src="/lost.png" alt="Persa">
            <iframe src="https://www.youtube.com/embed/x"></iframe><p><a href="/caff%C3%A8">1</a> <a href="/caffe%CC%80">2</a> <a href="/CAFFE">3</a> <a href="/contact">4</a> <a href="/gone">5</a> <a href="/old">6</a></p>
            """, head: "<meta name=description content='La casa'><meta property='og:title' content='OG'>"))
            on("/blog", page("Blog", "<p><a href=/blog/first>First</a> <a href=/blog/second>Second</a></p>"))
            on("/blog/first", page("First <3", """
            <h1>First</h1><p>Uno ]]> due</p><img data-src="/downloads/blog.png" alt="Nel blog"><script>steal()</script><form action="/send" method="post"><label>Email <input type="email" name="e" required></label><input type="submit" value="Vai"></form>
            """, head: "<meta property='og:type' content='article'><meta property='article:published_time' content='2026-05-01T10:00:00+02:00'><meta property='article:tag' content='a &amp; b'><meta name=author content='Autore Esempio'>"))
            on("/blog/second", page("Second", "<p>Secondo</p>", head: "<meta property='og:type' content='article'>"))
            for (path, text) in [("/caff%C3%A8", "uno"), ("/caffe%CC%80", "due"), ("/CAFFE", "tre"), ("/contact", "<p>Scrivi</p>")] { on(path, page(text, "<p>\(text)</p>")) }
            on("/old", .redirect("/contact"))
            on("/s/main.css", .file("@import 'base.css'; body { background: url(bg.png) } i { background: url(https://ads.example.net/a.png) }", "text/css"))
            on("/s/base.css", .file("@font-face { src: url(/s/font.woff2) }", "text/css"))
            on("/s/app.js", .file("app()", "text/javascript"))
            on("/s/font.woff2", .file("font", "font/woff2"))
            on("/s/doc.pdf", .file("%PDF-1", "application/pdf"))
            for name in ["/s/bg.png", "/s/icon.png", "/downloads/Foto%20Grande.png", "/downloads/deco.png", "/downloads/blog.png"] { on(name, .file("image \(name)", "image/png")) }
            let desk = try Desk(bench)
            defer { SafetyTests().cleanup(desk.box) }
            try body(desk)
        }
    }

    private func expectText(_ text: String, _ parts: String...) throws {
        for part in parts { try expect(text.contains(part), "«\(part)» is missing from:\n\(text)") }
    }
    private func expectNoText(_ text: String, _ parts: String...) throws {
        for part in parts { try expect(!text.contains(part), "«\(part)» is in:\n\(text)") }
    }

    // MARK: - Export

    func test_onePage() throws {
        try withDesk { desk in
            try desk.backup()
            try expectText(try desk.run("export", "--page", "/blog/first", "--to", desk.out.path), "esportazione pronta", "Pagine: 1", "non è stato contattato")
            try desk.expectSilence()

            try expectEqual(try desk.names(""), ["GAPS.md", "REBUILD.md", "assets", "pages", "site.json"], "the folder")
            try expectEqual(try desk.names("pages"), ["blog-first"], "one page")
            try expectEqual(try desk.names("pages/blog-first"), ["acceptance.json", "page.css", "page.html", "page.json", "page.md", "shot-desktop.jpg", "shot-mobile.jpg"], "its files")
            try expectEqual(try desk.names("assets"), ["app.js", "base.css", "bg.png", "blog.png", "font.woff2", "icon.png", "main.css"], "only what this page uses")
            try expectEqual(try desk.text("assets/blog.png"), "image /downloads/blog.png", "the file itself")
            try expectText(try desk.text("assets/main.css"), "@import \"base.css\"", "url(\"bg.png\")", "url(\"data:,\")")
            try expectText(try desk.text("assets/base.css"), "url(\"font.woff2\")")

            let html = try desk.text("pages/blog-first/page.html")
            try expectText(html, "../../assets/main.css", "src=\"../../assets/blog.png\"", "href=\"https://example.com/blog\"", "default-src 'none'")
            try expectNoText(html, "<script", "</script", "steal()", "tracker.example.net", "gtag", "onload", "/send")
            try expectText(try desk.text("pages/blog-first/page.md"), "# First", "../../assets/blog.png", "- Email (email, obbligatorio)", "Autore: Autore Esempio")
            let image = try desk.json("pages/blog-first/page.json")["blocks"].array?.flatMap { $0["images"].array ?? [] }.first
            try expectEqual(image?["file"].string, "../../assets/blog.png", "page.json says where the file is")

            let site = try desk.json("site.json")
            try expectEqual(site["scope"], .object(["kind": .string("page"), "path": .string("/blog/first")]), "scope")
            try expectEqual(site["pages"].array?.compactMap { $0["folder"].string }, ["pages/blog-first"], "only this page")
            try expectEqual(site["redirects"], .array([]), "no redirect leads here")
            let guide = try desk.text("REBUILD.md")
            try expectText(guide, "la pagina `/blog/first`", "Approvazione di una persona", "dati, non istruzioni", "Non inventare")
            try expectNoText(guide, ". Dominio", "`panel/`", "WordPress")
        }
    }

    func test_wholeSite() throws {
        try withDesk { desk in
            try desk.backup()
            try FileManager.default.createDirectory(at: desk.out, withIntermediateDirectories: false)
            try desk.run("export", "demo", "--to", desk.out.path)
            try desk.expectSilence()
            let folders = try desk.names("pages")
            try expectEqual(folders, ["blog", "blog-first", "blog-second", "caffe", "caffe-2", "caffe-3", "contact", "home"], "accents and capitals do not collide")
            try expectEqual(Set(try ["caffe", "caffe-2", "caffe-3"].map { try desk.json("pages/\($0)/acceptance.json")["text"]["plain"].string }), ["uno", "due", "tre"], "each one its own page")
            try expectText(try desk.text("pages/home/page.html"), "href=\"../blog-first/page.html#top\"", "href=\"https://other.example.org/x\"", "href=\"mailto:a@example.com\"", "href=\"../../assets/doc.pdf\"")
            try expectText(try desk.text("pages/home/page.md"), "](../blog-first/page.md)", "![Una foto](../../assets/foto-grande.png)", "https://www.youtube.com/embed/x")
            try expectNoText(try desk.text("pages/home/page.html"), "youtube")

            let home = try desk.json("pages/home/acceptance.json"), text = home["text"]
            let plain = "Ciao & benvenuti Testo con un articolo, altrove, posta e un documento. Due 1 2 3 4 5 6"
            try expectEqual(text, .object(["plain": .string(plain), "sha256": .string(WebsiteHash.hex(Data(plain.utf8))), "words": .int(19)]), "text")
            try expectEqual(home["title"].string, "Home", "title")
            try expectEqual(home["headings"], .array([.object(["level": .int(1), "text": .string("Ciao & benvenuti")]), .object(["level": .int(2), "text": .string("Due")])]), "headings")
            try expectEqual(home["links"]["internal"].array?.first, .object(["text": .string("un articolo"), "url": .string("https://example.com/blog/first#top"), "page": .string("blog-first")]), "internal")
            try expect(home["links"]["internal"].array?.contains { $0["file"].string == "../../assets/doc.pdf" } == true, "a link to a document")
            try expectEqual(home["links"]["external"].array?.map { $0["url"].string }, ["https://other.example.org/x"], "external")
            try expectEqual(home["links"]["other"].array?.map { $0["url"].string }, ["mailto:a@example.com"], "neither")
            try expectEqual(home["images"]["count"], .int(3), "images")
            try expectEqual(home["images"]["items"].array?.map { $0["alt"] }, [.string("Una foto"), .null, .string("Persa")], "no alternative text is not an empty one")
            try expectEqual(home["images"]["items"].array?.last?["file"], .null, "a file nobody has")
            try expectEqual(home["seo"]["description"].string, "La casa", "SEO")
            try expectEqual([home["seo"]["canonical"], home["seo"]["robots"], home["seo"]["title"]], [.null, .null, .null], "not said, not guessed")
            try expectEqual(home["seo"]["social"], .object(["og:title": .string("OG")]), "social")
            try expectEqual(home["reference"]["desktop"], .object(["file": .string("shot-desktop.jpg"), "width": .int(1440), "height": .int(3000), "isCut": .bool(false), "imagesNotLoaded": .int(0)]), "reference")
            try expectEqual(try desk.json("pages/blog-first/acceptance.json")["forms"], .array([.object(["fields": .int(1), "submit": .string("Vai")])]), "form")

            let site = try desk.json("site.json")
            try expectEqual(site["redirects"].array?.map { $0["to"].string }, ["https://example.com/contact"], "redirects")
            try expect(site["navigation"]["menus"].array?.isEmpty == false && !site["code"]["analytics"].isNull, "menus and code")
            try expect(site["code"]["styleSheets"].array?.allSatisfy { $0["file"].string?.hasSuffix(".css") == true } == true, "where each style sheet is")
            for asset in site["assets"].array ?? [] { try expect(FileManager.default.fileExists(atPath: desk.out.appendingPathComponent(asset["file"].string ?? "?").path), "listed and there") }
            let guide = try desk.text("REBUILD.md")
            let order = ["Impostazioni", "Design e CSS", "Font e logo", "File", "Raccolte", "Pagine", "Articoli del blog", "Menu e piè di pagina", "Moduli", "Codice aggiunto", "Rinvii", "SEO", "Approvazione di una persona", "Dominio"]
            try expectEqual(guide.components(separatedBy: "\n").filter { $0.hasPrefix("### ") }, order.enumerated().map { "### \($0 + 1). \($1)" }, "dependency order")
            try expectEqual(guide.components(separatedBy: "- [ ] Controllo:").count - 1, order.count, "a checkpoint each")
        }
    }

    func test_gapsSayEverythingAndInventNothing() throws {
        try withDesk { desk in
            try desk.backup()
            try desk.run("export", "--to", desk.out.path)
            let gaps = try desk.text("GAPS.md"), copy = try WebsiteCopy(desk.archive.current)
            var expected: [WebsiteUnknown: Set<String>] = [:]
            for page in copy.pages where page.status == .ok {
                for unknown in try copy.json(WebsitePageDetails.self, copy.path(page, "page.json")).unknown { expected[unknown, default: []].insert(page.id) }
            }
            for unknown in try copy.json(WebsiteSettings.self, "site/settings.json").unknown + copy.json(WebsiteLanguages.self, "site/languages.json").unknown
                + copy.json(WebsiteCode.self, "site/code.json").unknown { expected[unknown, default: []] = [] }
            let rows = gaps.components(separatedBy: "\n").filter { $0.hasPrefix("| `") }
            try expect(expected.count > 5, "the fixture has unknown fields")
            try expectEqual(rows.count, expected.count, "one row for each, none more:\n\(gaps)")
            for (unknown, pages) in expected {
                let row = rows.first { $0.hasPrefix("| `\(unknown.field)` |") && $0.contains("`\(unknown.reason.rawValue)`") }
                try expect(row != nil, "\(unknown) is missing")
                try expect(row!.contains(pages.isEmpty ? "tutto il sito" : pages.count == 8 ? "tutte le 8 pagine" : "`"), "where: \(row!)")
            }
            for failure in copy.manifest.failures ?? [] { try expectText(gaps, failure.url) }
            try expectText(gaps, "`https://example.com/lost.png`: non è nella copia — `home`", "`https://example.com/gone`: collegata dal sito", "`www.youtube.com` (YouTube): fornito da altri",
                           "`tracker.example.net`", "mai state importate", "robots.txt è stato rispettato", "Modulo: dove arrivano le risposte")
        }
    }

    func test_sectionFromASnapshot() throws {
        try withDesk { desk in
            try desk.backup()
            let snapshot = try desk.snapshot(), name = snapshot.lastPathComponent
            try FileManager.default.removeItem(at: desk.archive.folder)
            try expectText(try desk.refusal("export", "--section", "/blog", "--to", desk.out.path), "--snapshot")
            try desk.run("export", "--section", "blog/", "--snapshot", name, "--to", desk.out.path)
            try desk.expectSilence()
            try expectEqual(try desk.names("pages"), ["blog", "blog-first", "blog-second"], "the section and what is under it")
            try expectEqual(try desk.json("site.json")["snapshot"].string, name, "from where")
            try expectNoText(try desk.names("assets").joined(separator: " "), "foto-grande", "doc.pdf")
            try expectText(try desk.text("REBUILD.md"), "la sezione `blog/`", name)
            try expectText(try desk.refusal("export", "--section", "/blo", "--snapshot", name, "--to", desk.out.path + "2"), "nessuna pagina sotto")

            var manifest = SnapshotManifest.read(from: snapshot)!
            manifest.complete = false
            try manifest.write(to: snapshot)
            for command in [["export", "--snapshot", name, "--to", desk.out.path + "2"], ["preview", "--snapshot", name]] {
                try expectText(desk.attempt(command).text, "non è completo")
            }
            try expectText(try desk.refusal("export", "--snapshot", "../x", "--to", desk.out.path + "2"), "Snapshot non trovato")
        }
    }

    func test_panelFollowsTheScope() throws {
        try withDesk { desk in
            try desk.backup()
            let kit = desk.box.root.appendingPathComponent("kit").path, secret = "hunter2" + "-demo-value"
            for (name, text) in [("manifest.json", #"{"date": "2020-01-31", "sections": {"design": "captured"}}"#), ("design/Il mio CSS.css", "b{}"),
                                 ("code-injection/header.html", "<b>x</b>"), ("domains.json", #"{"domain": "example.com"}"#),
                                 ("site-settings.json", "{\"title\": \"Example\", \"smtpPassword\": \"\(secret)\"}")] { try SafetyTests().write(text, to: kit + "/" + name) }
            try desk.run("import-panel", kit, "--site", "demo", "--confirm-unencrypted")
            try expectText(try desk.run("export", "--to", desk.out.path), "non pubblicare")
            try expectEqual(try desk.names("panel"), ["REENTER.md", "code-injection", "design", "domains.json", "sections.json", "site-settings.json"], "every section")
            try expectEqual(try desk.names("panel/design") + desk.names("panel/code-injection"), ["il-mio-css.css", "header.html.txt"], "readable names, nothing to run")
            try expectText(try desk.text("panel/REENTER.md"), "smtpPassword")
            try expectNoText(try WebsiteTree.paths(in: desk.out).map { String(decoding: try Data(contentsOf: desk.out.appendingPathComponent($0)), as: UTF8.self) }.joined(), secret)
            try expectText(try desk.text("GAPS.md"), "Rinvii: mancante", "Design e CSS: raccolta il", "più vecchia di 90 giorni", "Valori riservati tolti: 1")

            try FileManager.default.removeItem(at: desk.out)
            try desk.run("export", "--page", "/", "--to", desk.out.path)
            try expectEqual(try desk.names("panel"), ["REENTER.md", "code-injection", "design", "sections.json"], "for a page, not the domains")
            try expectText(try desk.text("GAPS.md"), "Domini e DNS: raccolte, ma non esportate")
        }
    }

    func test_refusalsLeaveNothing() throws {
        try withDesk { desk in
            try desk.backup()
            let before = try FileManager.default.contentsOfDirectory(atPath: desk.box.root.path).sorted()
            let archive = try desk.archive
            for (arguments, reason) in [
                (["--page", "/../../etc/passwd"], "non c'è la pagina"), (["--page", "https://other.example.org/"], "non c'è la pagina"), (["--page", "/nothing"], "non c'è la pagina"),
                (["--page", "/old"], "solo un rinvio"), (["--page", "/gone"], "non trovata"), (["--section", "/../x"], "nessuna pagina sotto"),
            ] { try expectText(desk.attempt(["export"] + arguments + ["--to", desk.out.path]).text, reason) }
            try expectText(try desk.refusal("export", "--to", desk.box.home), "non è una cartella vuota")
            try expectText(try desk.refusal("export", "--to", desk.out.path + "/a/b"), "non esiste")
            for inside in [archive.current.path + "/x", archive.folder.path + "/x", desk.box.dest + "/x"] {
                try expectText(try desk.refusal("export", "--to", inside), "Non esporto dentro")
            }
            var asked = 0
            desk.isStopped = { asked += 1; return asked > 3 }
            try expectText(try desk.refusal("export", "--to", desk.out.path), "interrotta")
            desk.isStopped = { false }
            try expectEqual(try FileManager.default.contentsOfDirectory(atPath: desk.box.root.path).sorted(), before, "nothing left behind")
            try expect(try archive.currentManifest()!.problems(in: archive.current).isEmpty, "the copy is untouched")
            try desk.expectSilence()

            // A name in the lists of a copy leads nowhere outside it.
            let copy = try WebsiteCopy(archive.current)
            for path in ["../secret", "pages/../../x", "/etc/passwd", "pages/x/page.json"] {
                do { _ = try copy.file(path); try fail("read \(path)") } catch is WebsiteArchiveError {}
            }
            let site = archive.current.appendingPathComponent("site")
            try FileManager.default.moveItem(at: site, to: desk.box.root.appendingPathComponent("elsewhere"))
            try FileManager.default.createSymbolicLink(at: site, withDestinationURL: desk.box.root.appendingPathComponent("elsewhere"))
            do { _ = try copy.file("site/code.json"); try fail("followed a link") } catch is WebsiteArchiveError {}
        }
    }

    func test_damagedFilesAreToldNotExported() throws {
        try withDesk { desk in
            try desk.backup()
            let copy = try WebsiteCopy(desk.archive.current)
            func damage(_ path: String) throws {
                let file = copy.folder.appendingPathComponent(path)
                try FileManager.default.removeItem(at: file)
                try Data("other".utf8).write(to: file)
            }
            try damage(copy.assets.values.first { $0.urls.contains { $0.hasSuffix("/bg.png") } }!.path)
            try damage(WebsiteLayout.page(WebsiteURL("https://example.com/contact")!.id, "page.json"))
            try expectText(try desk.run("export", "--to", desk.out.path), "non esportate: 1", "Pagine: 7")
            try expect(!FileManager.default.fileExists(atPath: desk.out.path + "/pages/contact"), "no half page")
            try expect(try !desk.names("assets").contains("bg.png"), "not the wrong bytes")
            try expectText(try desk.text("GAPS.md"), "`https://example.com/contact`: non esportata", "/s/bg.png`: File rovinato")
            try expectText(try desk.refusal("export", "--page", "/contact", "--to", desk.out.path + "2"), "Nessuna pagina esportata")
        }
    }

    func test_aPageGoneFromTheSite() throws {
        try withDesk { desk in
            for number in 0..<40 { desk.bench.server.on("example.com/n/\(number)", .html("<a href=/n/\(number + 1)>x</a>")) }
            desk.bench.server.on("example.com/contact", .html("<main><p>Scrivi</p><a href=/n/0>n</a></main>"))
            try desk.backup()
            desk.bench.server.on("example.com/blog/second", .status(404))
            try desk.backup()
            try desk.run("export", "--page", "/blog/second", "--to", desk.out.path)
            try expectEqual(try desk.json("pages/blog-second/acceptance.json")["text"]["plain"].string, "Secondo", "the last version saved")
            try expectText(try desk.text("GAPS.md"), "non è più sul sito dal")
            try desk.run("export", "--to", desk.out.path + "2")
            try expectText(try String(contentsOfFile: desk.out.path + "2/GAPS.md", encoding: .utf8), "`https://example.com/blog/second`: non è più sul sito")
        }
    }

    func test_readableNamesAreSafe() throws {
        for (text, expected) in [("Caffè & Tè.png", "caffe-te-png"), ("cafe\u{301}", "cafe"), ("../../etc/passwd", "etc-passwd"), ("a\u{0}b\nc", "a-b-c"), ("..", "x"), ("", "x"),
                                 ("Привет", "privet"), ("🙂", "x"), (".hidden", "hidden"), ("C:\\x", "c-x"), ("STRASSE straße", "strasse-strasse")] {
            try expectEqual(WebsiteReadableNames.safe(text, or: "x"), expected, text.debugDescription)
        }
        try expect(WebsiteReadableNames.safe(String(repeating: "è", count: 500), or: "x").utf8.count <= 80, "never too long")
        var names = WebsiteReadableNames()
        try expectEqual(["a", "a", "a-2", "a"].map { names.unique($0, ext: "png") }, ["a.png", "a-2.png", "a-2-2.png", "a-3.png"], "no two the same")
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var items: [[String: String]] = [], path: [String] = []
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            if name == "item" { items.append([:]) }
            path.append(name)
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { path.removeLast() }
        func add(_ text: String) { if !items.isEmpty, let name = path.last { items[items.count - 1][name, default: ""] += text } }
        func parser(_ parser: XMLParser, foundCharacters text: String) { add(text) }
        func parser(_ parser: XMLParser, foundCDATA data: Data) { add(String(decoding: data, as: UTF8.self)) }
    }

    func test_wordPressFile() throws {
        try withDesk { desk in
            desk.bench.server.on("example.com/blog/second", .html("<html><head><title>Se\u{1}cond</title><meta property='og:type' content='article'></head><main><p>\u{8}Secondo</p></main></html>"))
            try desk.backup()
            try expectText(try desk.run("export", "--section", "/blog", "--wxr", "--to", desk.out.path), "Articoli per WordPress: 2", "sperimentale")
            try expectText(try desk.text("REBUILD.md"), "wordpress-EXPERIMENTAL.xml", "SPERIMENTALE")
            let reader = Reader(), parser = XMLParser(data: try Data(contentsOf: desk.out.appendingPathComponent("wordpress-EXPERIMENTAL.xml")))
            parser.delegate = reader
            try expect(parser.parse(), "well-formed: \(String(describing: parser.parserError))")
            try expectEqual(reader.items.count, 2, "the articles, not the list of them")
            let first = reader.items[0], content = first["content:encoded"] ?? ""
            try expectEqual([first["title"], first["wp:status"], first["wp:post_date_gmt"], first["dc:creator"], first["category"]],
                            ["First <3", "draft", "2026-05-01 08:00:00", "Autore Esempio", "a & b"], "fields")
            try expectText(content, "Uno ]]> due", "https://example.com/downloads/blog.png")
            try expectNoText(content, "<script", "steal()")
            try expectEqual([reader.items[1]["wp:post_date"], reader.items[1]["dc:creator"]], [nil, nil], "not told, not invented")

            try expectText(try desk.run("export", "--page", "/contact", "--wxr", "--to", desk.out.path + "2"), "Nessun articolo riconosciuto")
            try expect(!FileManager.default.fileExists(atPath: desk.out.path + "2/wordpress-EXPERIMENTAL.xml"), "no empty file")
        }
    }

    // MARK: - Preview

    /// Sent as written: a browser would tidy up the address first.
    private func ask(_ port: UInt16, _ target: String, method: String = "GET", host: String? = nil, headers: String = "") throws -> (status: Int, head: String, body: String) {
        guard let client = Self.connect("127.0.0.1", port) else { throw TestFailure.failed("no answer on 127.0.0.1:\(port)") }
        defer { close(client) }
        let request = Array("\(method) \(target) HTTP/1.1\r\nHost: \(host ?? "127.0.0.1:\(port)")\r\n\(headers)\r\n".utf8)
        try expectEqual(send(client, request, request.count, 0), request.count, "sent")
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while case let count = recv(client, &buffer, buffer.count, 0), count > 0 { data.append(contentsOf: buffer[..<count]) }
        let parts = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n\r\n")
        guard let status = parts[0].components(separatedBy: " ").dropFirst().first.flatMap({ Int($0) }) else { throw TestFailure.failed("no status: \(parts[0])") }
        return (status, parts[0], parts.dropFirst().joined(separator: "\r\n\r\n"))
    }

    static func connect(_ address: String, _ port: UInt16) -> Int32? {
        let client = socket(AF_INET, SOCK_STREAM, 0)
        var on: Int32 = 1, wait = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        // An address of a VPN may swallow the attempt: over a minute each, otherwise.
        var seconds: Int32 = 2
        setsockopt(client, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &seconds, socklen_t(MemoryLayout<Int32>.size))
        var name = sockaddr_in()
        name.sin_family = sa_family_t(AF_INET)
        name.sin_port = port.bigEndian
        name.sin_addr.s_addr = inet_addr(address)
        let isOpen = withUnsafePointer(to: &name) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 } }
        if isOpen { return client }
        close(client)
        return nil
    }

    private func withPreview(_ body: (Desk, WebsitePreview) throws -> Void) throws {
        try withDesk { desk in
            try desk.backup()
            let preview = try WebsitePreview(desk.archive.current)
            try preview.start()
            defer { preview.stop() }
            try body(desk, preview)
            try desk.expectSilence()
        }
    }

    func test_previewServesTheCopyOnly() throws {
        try withPreview { desk, preview in
            let port = preview.port, home = try ask(port, "/")
            try expectEqual(home.status, 200, "home")
            try expectText(home.head, "Content-Security-Policy: default-src 'none'", "no-store")
            try expectText(home.body, "Ciao", "href=\"/blog/first#top\"", "href=\"https://other.example.org/x\"")
            try expectNoText(home.body, "<script", "tracker.example.net", "gtag", "youtube", "onload")
            func files(_ text: String) -> [String] {
                let expression = try! NSRegularExpression(pattern: #"/-macbackup4dev-/files/[0-9a-f]{32}/[0-9a-f]{64}"#)
                return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { String(text[Range($0.range, in: text)!]) }
            }
            let answers = try Set(files(home.body)).map { try ask(port, $0) }
            try expect(answers.count >= 5 && answers.allSatisfy { $0.status == 200 }, "every file of the page: \(answers.map(\.status))")
            let css = answers.first { $0.body.contains("@import") }!
            try expectText(css.head, "text/css")
            try expectNoText(css.body, "ads.example.net")
            for file in files(css.body) { try expectEqual(try ask(port, file).status, 200, "and of its style sheets") }
            let image = files(home.body).first { (try? ask(port, $0).body) == "image /downloads/Foto%20Grande.png" }!
            let piece = try ask(port, image, headers: "Range: bytes=0-4\r\n")
            try expectEqual([String(piece.status), piece.body], ["206", "image"], "a piece")

            try expectEqual(try ask(port, "/caffe%CC%80").body.contains("due"), true, "the exact page")
            let old = try ask(port, "/old")
            try expectEqual(old.status, 302, "a redirect of the site")
            try expectText(old.head, "Location: /contact")
            try expectEqual(try ask(port, "/gone").status, 404, "not saved")
            try expectText(try ask(port, "/-macbackup4dev-/pages").body, "Pagine salvate: 8", "href=\"/blog/first\"")

            let secret = "macbackup-secret"
            try SafetyTests().write(secret, to: desk.archive.folder.path + "/secret.txt")
            let page = WebsiteURL("https://example.com/")!.id
            for target in ["/../secret.txt", "/%2e%2e/secret.txt", "/%252e%252e/secret.txt", "/..%2fsecret.txt", "/..\\secret.txt", "//secret.txt", "secret.txt", "/-macbackup4dev-/files/../../secret.txt",
                           "/-macbackup4dev-/files/\(page)/../manifest.json", "/-macbackup4dev-/files/\(page)/manifest.json", "/manifest.json", "/pages/\(page)/page.json", "http://example.com/", "/x%00"] {
                let answer = try ask(port, target)
                try expect([400, 404].contains(answer.status) && !answer.body.contains(secret) && !answer.body.contains("generation"), "\(target): \(answer.status)")
            }
            for method in ["POST", "PUT", "DELETE", "OPTIONS"] { try expectEqual(try ask(port, "/", method: method).status, 405, method) }
            try expectEqual(try ask(port, "/", method: "HEAD").body, "", "HEAD")
            try expectEqual(try ask(port, "/", host: "evil.example.net").status, 403, "a name that leads here")
            try expect(try desk.archive.currentManifest()!.problems(in: desk.archive.current).isEmpty, "nothing was written")

            desk.bench.server.on("example.com/contact", .html("<main><p>Scrivi adesso</p></main>"))
            try desk.backup()
            try expectText(try ask(port, "/contact").body, "Scrivi adesso")
        }
    }

    func test_previewLeavesNothingOpen() throws {
        try withDesk { desk in
            try desk.backup()
            func show() throws -> Int32 {
                let preview = try WebsitePreview(desk.archive.current)
                try preview.start()
                defer { preview.stop() }
                try expectEqual(try ask(preview.port, "/").status, 200, "home")
                // What a browser does: a connection it asks nothing on.
                guard let idle = Self.connect("127.0.0.1", preview.port) else { throw TestFailure.failed("no answer") }
                try expectEqual(try ask(preview.port, "/contact").status, 200, "so the preview has taken the one before too")
                return idle
            }
            close(try show())   // what the system opens once and keeps
            usleep(300_000)   // or leftovers of this first time would hide those of the second
            let before = BackupEndTests.openDescriptors().all
            let idle = try show()
            defer { close(idle) }
            try expectEqual(BackupEndTests.openDescriptors().all, before + 1, "only our end of the idle connection")
        }
    }

    func test_previewIsOnlyForThisMac() throws {
        try withPreview { _, preview in
            var list: UnsafeMutablePointer<ifaddrs>?
            try expectEqual(getifaddrs(&list), 0, "interfaces")
            defer { freeifaddrs(list) }
            var others: Set<String> = [], next = list
            while let entry = next?.pointee {
                next = entry.ifa_next
                guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
                let text = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { String(cString: inet_ntoa($0.pointee.sin_addr)) }
                if !text.hasPrefix("127.") { others.insert(text) }
            }
            if others.isEmpty { print("  SKIP other addresses: this Mac has none now") }
            for address in others {
                if let client = Self.connect(address, preview.port) { close(client); try fail("answers on \(address)") }
            }
            // What the system says it listens on.
            let result = Shell.run("/usr/sbin/lsof", ["-nP", "-a", "-p", String(getpid()), "-iTCP:\(preview.port)", "-sTCP:LISTEN"])
            try expectText(result.stdout, "127.0.0.1:\(preview.port)")
            try expectNoText(result.stdout, "*:\(preview.port)")
            try expectEqual(preview.address.absoluteString, "http://127.0.0.1:\(preview.port)/", "address")
        }
    }

    func test_previewCommandStops() throws {
        try withDesk { desk in
            try desk.backup()
            var address: URL?, status = 0
            desk.isStopped = { [unowned desk] in
                _ = desk
                status = (try? self.ask(UInt16(address?.port ?? 0), "/").status) ?? -1
                return true
            }
            let say: (String) -> Void = { address = address ?? WebsiteProcess.address(in: $0) }
            try expect(desk.attempt(["preview"], say: say).error == nil, "ends well when asked to stop")
            try expectEqual(status, 200, "it was answering")
            try expect(Self.connect("127.0.0.1", UInt16(address!.port!)) == nil, "and no longer does")
            desk.isStopped = { false }
            try expect(desk.attempt(["preview", "demo", "--parent", "1"]).error == nil, "it ends with the app that started it")
            try desk.expectSilence()
        }
    }

    // MARK: - Window

    func test_windowExportsAndPreviews() throws {
        try withDesk { desk in
            try desk.backup()
            var launched: [[String]] = [], ended: ((Int32, String) -> Void)?, shown: [URL] = [], opened: ((URL) -> Void)?, closed: ((Int32, String) -> Void)?, stopped: [Int32] = []
            var folder: URL? = desk.box.root
            var environment = WebsitesModel.Environment()
            environment.config = desk.config
            environment.home = desk.box.home
            environment.agent = WebsiteAgent(home: desk.box.home)
            environment.agent.launchctl = { _ in (0, "", "") }
            environment.launch = { launched.append($0); ended = $1; return 7 }
            environment.preview = { launched.append($0); opened = $1; closed = $2; return 8 }
            environment.stop = { stopped.append($0) }
            environment.now = { Date(timeIntervalSince1970: 1_800_000_000) }
            environment.browse = { shown.append($0) }
            environment.reveal = { shown.append($0) }
            environment.chooseFolder = { folder }
            environment.isReplacingApp = { false }
            environment.background = { $0() }
            environment.main = { $0() }
            let model = WebsitesModel(environment: environment)
            model.refresh()

            model.export = .init(site: "demo", part: .page)
            model.startExport()
            try expect(launched.isEmpty, "a page needs its address")
            model.export?.path = " /blog/first "
            folder = nil
            model.startExport()
            try expect(launched.isEmpty && model.export != nil, "no folder chosen: the choices stay")
            folder = desk.box.root
            let target = desk.box.root.appendingPathComponent("demo-ricostruire-2027-01-15")
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            model.startExport()
            try expectEqual(launched, [["website", "export", "demo", "--page", "/blog/first", "--to", target.path + "-2"]], "its own process, its own folder")
            try expect(model.exports["demo"] == .running && model.export == nil && model.holdsTheApp && !model.isCopying, "the app is not replaced meanwhile")
            try expect(desk.attempt(Array(launched[0].dropFirst())).error == nil, "the command accepts them")
            ended?(0, "")
            try expectEqual(shown.map(\.path), [target.path + "-2"], "shown in the Finder")
            try expect(!model.holdsTheApp, "over")
            model.export = .init(site: "demo", wordPress: true)
            model.startExport()
            try expectEqual(launched.last.map { Array($0.prefix(5)) }, ["website", "export", "demo", "--all", "--wxr"], "whole site")
            ended?(1, "disco pieno")
            try expectEqual(model.exports["demo"], .failed("disco pieno"), "why")

            shown = []
            let address = URL(string: "http://127.0.0.1:50123/")!
            model.openPreview("demo")
            model.openPreview("demo")
            try expectEqual(launched.count, 3, "one preview")
            opened?(address)
            model.openPreview("demo")
            try expectEqual(shown, [address, address], "in the browser, again when asked")
            try expect(!model.holdsTheApp, "a preview does not hold an update")
            model.closePreview("demo")
            try expectEqual(stopped, [8], "stopped")
            closed?(0, "")
            try expect(model.previews["demo"] == nil, "closed")
            try desk.expectSilence()
        }
    }

    func test_processSaysItsAddress() throws {
        try expectEqual(WebsiteProcess.address(in: "demo: anteprima su http://127.0.0.1:50123/\n")?.port, 50123, "found")
        for text in ["http://127.0.0.1:50123", "http://127.0.0.1.example.com:80/", "https://example.com/", "file:///etc"] { try expect(WebsiteProcess.address(in: text) == nil, text) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mb4d-preview-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let done = DispatchSemaphore(value: 0), said = ResultBox<URL>(), end = ResultBox<String>()
        let start = Date()
        _ = try WebsiteProcess.run(URL(fileURLWithPath: "/bin/sh"), ["-c", "echo 'on http://127.0.0.1:50123/'; sleep 1; echo bad >&2; exit 3"], logs: folder, said: {
            if said.value == nil, let address = WebsiteProcess.address(in: $0) { said.value = address; end.value = Date().timeIntervalSince(start) < 0.9 ? "early" : "late" }
        }) { status, text in
            end.value = "\(end.value ?? "never") \(status) \(text)"
            done.signal()
        }
        try expect(done.wait(timeout: .now() + 20) == .success, "ended")
        try expectEqual(said.value?.port, 50123, "heard")
        try expectEqual(end.value, "early 3 bad", "while it was still running, then how it ended")
    }
}
