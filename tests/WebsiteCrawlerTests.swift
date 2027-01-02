import Darwin
import Foundation

final class WebsiteCrawlerTests {
    // MARK: - Helpers

    /// A mock site, an archive in a temporary folder and a clock that never really waits.
    final class Bench {
        let server: MockSiteServer
        let clock = MockClock()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mb4d-crawl-\(UUID().uuidString)")
        let archive: WebsiteArchive
        /// Where a name leads. Everything else is a public address.
        var addresses: [String: String] = [:]
        var times: [Date] = []
        var adapters: [WebsiteAdapter] = []
        var limits = SafeFetcher.Limits()
        var rate = 1.0
        var robots = WebsiteRobotsPolicy.respect
        /// Stops the crawl before this request.
        var stopAfter = Int.max
        var isStopped: () -> Bool = { false }
        /// Most tests are not about pictures.
        var camera: WebsiteScreenshots.OpenCamera?

        init() throws {
            server = try MockSiteServer()
            archive = try WebsiteArchive(siteID: WebsiteURL("https://example.com/")!.id, root: root)
        }

        func close() {
            server.stop()
            try? FileManager.default.removeItem(at: root)
        }

        var boundary: SafeFetcher.Boundary {
            SafeFetcher.Boundary(
                resolve: { [unowned self] in [WebsiteAddress(addresses[$0] ?? "93.184.216.34")!] },
                connectTo: { [unowned self] in times.append(clock.now); return server.connect(to: $0) },
                now: { [clock] in clock.now }, sleep: { [clock] in clock.advance($0) })
        }

        @discardableResult
        func crawl(_ options: WebsiteCrawler.Options = .init()) throws -> WebsiteCrawlReport {
            let site = try WebsiteConfig(name: "test", url: "https://example.com", rate: rate, robots: robots.rawValue).site()
            return try WebsiteCrawler.run(site, archive: archive, options: options, environment: .init(
                adapters: adapters, boundary: boundary, limits: limits,
                gate: WebsiteSwapGate(backupIsRunning: { false }, wait: { _ in }),
                camera: camera, isCancelled: { [unowned self] in times.count >= stopAfter || isStopped() }, version: "9.9"))
        }

        @discardableResult
        func complete(_ options: WebsiteCrawler.Options = .init()) throws -> WebsiteManifest {
            let report = try crawl(options)
            guard case .swapped(let manifest) = report.outcome else { throw TestFailure.failed("not completed: \(report.outcome)") }
            try expect(try manifest.problems(in: archive.current).isEmpty, "consistent archive")
            return manifest
        }

        var index: [String: WebsitePage] {
            let pages = WebsiteJSON.read(WebsiteIndex.self, archive.current.appendingPathComponent("index.json"))?.pages ?? []
            return Dictionary(uniqueKeysWithValues: pages.map { ($0.url, $0) })
        }
        /// Path → status, for the pages of example.com.
        var statuses: [String: String] {
            Dictionary(uniqueKeysWithValues: index.map { ($0.key.replacingOccurrences(of: "https://example.com", with: ""), $0.value.status.rawValue) })
        }
        var assets: [WebsiteAsset] {
            WebsiteJSON.read(WebsiteAssetList.self, archive.current.appendingPathComponent("assets.json"))?.assets ?? []
        }
        func details(_ path: String) throws -> WebsitePageDetails {
            let file = WebsiteLayout.page(WebsiteURL("https://example.com" + path)!.id, "page.json")
            guard var page = WebsiteJSON.read(WebsitePageDetails.self, archive.current.appendingPathComponent(file)) else {
                throw TestFailure.failed("no page.json for \(path)")
            }
            // Without a camera every page says so.
            if camera == nil { page.unknown.removeAll { $0.field.hasPrefix("screenshots.") } }
            return page
        }
        /// Which file each one is, and its date.
        func identities() throws -> [String: [Int]] {
            var result: [String: [Int]] = [:]
            for path in try WebsiteTree.paths(in: archive.current) {
                var info = stat()
                guard lstat(archive.current.path + "/" + path, &info) == 0 else { throw TestFailure.failed("lstat \(path)") }
                result[path] = [Int(info.st_ino), info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
            }
            return result
        }
        func count(_ address: String) -> Int { server.asked.filter { $0 == address }.count }

        func smallSiteHome(_ pages: Int) {
            server.on("example.com/", .html((1...pages).map { "<a href='/\($0)'>\($0)</a>" }.joined()))
        }

        /// Home → /1 … /n, each with one image of its own.
        func smallSite(_ pages: Int) {
            smallSiteHome(pages)
            for page in 1...pages {
                server.on("example.com/\(page)", .html("<title>Page \(page)</title><img src=/\(page).png>"))
                server.on("example.com/\(page).png", .file("image \(page)", "image/png"))
            }
        }
    }

    func withBench(_ body: (Bench) throws -> Void) throws {
        let bench = try Bench()
        defer { bench.close() }
        try body(bench)
        // Whatever a test did: reading only, no cookie, no password, never the panel.
        for request in bench.server.requests {
            try expect(["GET", "HEAD"].contains(request.method), "method \(request.method)")
            try expect(request.headers["cookie"] == nil && request.headers["authorization"] == nil, "identity sent to \(request.path)")
            try expectEqual(request.headers["user-agent"], "MacBackup4Dev/9.9 (website backup; read-only)", "honest name")
            let parts = request.path.lowercased().split(whereSeparator: { "/?".contains($0) })
            try expect(!parts.contains("api") && !parts.contains("config"), "reserved path \(request.path)")
        }
        let leftovers = try WebsiteTree.paths(in: bench.archive.partial)
        try expect(leftovers.isEmpty, "downloads left behind: \(leftovers)")
    }

    private func gaps(_ times: [Date]) -> [TimeInterval] { zip(times.dropFirst(), times).map { $0.timeIntervalSince($1).rounded() } }

    private func refusal(_ body: () throws -> Void) -> SafeFetcher.Failure? {
        do { try body(); return nil } catch { return error as? SafeFetcher.Failure }
    }

    // MARK: - Rules without a network

    func test_onlyPublicAddressesAreAllowed() throws {
        let refused = ["127.0.0.1", "0.0.0.0", "10.1.2.3", "100.64.0.1", "100.127.255.255", "169.254.169.254", "172.16.0.1", "172.31.9.9",
                       "192.168.1.1", "224.0.0.1", "255.255.255.255", "::", "::1", "::ffff:127.0.0.1", "::ffff:10.0.0.1", "::ffff:0:0",
                       "fc00::1", "fdff::1", "fe80::1", "ff02::1", "64:ff9b::192.168.1.1", "2002:0a00:0001::", "2001:db8::1", "::7f00:1"]
        for text in refused { try expectEqual(WebsiteAddress(text)?.isPublic, false, text) }
        for text in ["93.184.216.34", "100.128.0.1", "172.32.0.1", "8.8.8.8", "::ffff:8.8.8.8", "2606:4700::1111", "64:ff9b::8.8.8.8"] {
            try expectEqual(WebsiteAddress(text)?.isPublic, true, text)
        }
        try expectEqual(try WebsiteAddress.resolve("127.0.0.1"), [.v4([127, 0, 0, 1])], "the system resolver is read correctly")
        try expectEqual(try WebsiteAddress.resolve("::1"), [WebsiteAddress("::1")!], "IPv6 too")
    }

    func test_robotsRules() throws {
        let robots = WebsiteRobots(Data("""
        User-agent: other
        Disallow: /
        User-agent: *
        Crawl-delay: 7
        Disallow: /all
        User-agent: x
        User-Agent: MacBackup4Dev/4.7 # us
        Disallow: /private
        Allow: /private/open
        Disallow: /*?format=
        Disallow: /*.gif$
        Disallow: /caffè
        Disallow:
        Sitemap: https://example.com/a.xml
        Crawl-delay: 3
        """.replacingOccurrences(of: "\n", with: "\r\n").utf8))
        let expected = ["/": true, "/all": true, "/private": false, "/privateer": false, "/private/open/x": true, "/a?format=json": false,
                        "/a?x=format": true, "/a.gif": false, "/a.gif?x": true, "/caff%C3%A8": false, "/robots.txt": true]
        for (path, isAllowed) in expected {
            try expectEqual(robots.allows(WebsiteURL("https://example.com" + path)!), isAllowed, path)
        }
        try expectEqual(robots.sitemaps, ["https://example.com/a.xml"], "sitemaps")
        try expectEqual(robots.crawlDelay, 3, "the delay of our group")
        let everyone = WebsiteRobots(Data("User-agent: *\nDisallow: /all\nAllow: /all".utf8))
        try expect(everyone.allows(WebsiteURL("https://example.com/all")!), "Allow wins a tie")
        let hostile = WebsiteRobots(Data(("User-agent: *\nDisallow: /" + String(repeating: "*a", count: 2000) + "b$").utf8))
        try expect(hostile.allows(WebsiteURL("https://example.com/" + String(repeating: "a", count: 5000))!), "a hostile pattern ends")
    }

    func test_waitingTimes() throws {
        let now = Date(timeIntervalSince1970: 784_111_777 - 120) // Sun, 06 Nov 1994 08:49:37 GMT, two minutes before
        for text in ["120", "Sun, 06 Nov 1994 08:49:37 GMT", "Sunday, 06-Nov-94 08:49:37 GMT", "Sun Nov  6 08:49:37 1994"] {
            try expectEqual(WebsiteBackoff.wait(retryAfter: text, inARow: 4, now: now), 120, text)
        }
        try expectEqual((1...6).map { WebsiteBackoff.wait(retryAfter: $0 == 2 ? "soon" : nil, inARow: $0, now: now) },
                        [60, 120, 240, 480, 900, 900], "one minute, doubling, 15 at most")
    }

    func test_htmlDiscovery() throws {
        let html = WebsiteHTML(Data("""
        <!DOCTYPE html><html lang=it><head><title> Caff&egrave; &amp; t&#232;\n </title><base href="/dir/">
        <link rel="canonical" href="/canon"><link rel=alternate hreflang=en href="/en"><link rel=next href="?p=2">
        <link rel="shortcut icon" href=/i.ico><link rel=stylesheet href=s.css><link rel=dns-prefetch href=//x.example.org>
        <style>/* url(no.png) */ @import 'b.css'; @font-face{src:url( "f.woff2" )} p{background:url(data:image/png;base64,xx)}</style>
        <script>var a = "<a href='/not-a-link'>";</script><!-- <a href="/commented"> --></head>
        <A HREF='a?x=1&amp;y=2#z'>1</A><a href="//example.org/z">2</a><a href="mailto:a@example.com">3</a><a href="javascript:x()">4</a><a href="#top">5</a>
        <a href="../up/./x">6</a><a href="\\back">7</a><a href="caffè x">8</a>
        <img src=1.png srcset="2.png 1x, c_1,w_2/3.png 2x,4.png" data-src=5.png><div style="background:url('6.png')"></div>
        <iframe src="https://video.example.org/v"></iframe><form action="/submit"><input type=image src=7.png></form><p <a href="/last">x</a><a href="/cut
        """.utf8))
        let references = WebsiteReferences(html, base: WebsiteURL("https://example.com/page")!)
        func paths(_ urls: [WebsiteURL]) -> [String] { urls.map { $0.absolute.replacingOccurrences(of: "https://example.com", with: "") } }
        try expectEqual(html.title, "Caffè & tè", "title")
        try expectEqual(paths(references.links), ["/canon", "/en", "/dir/?p=2", "/dir/a?x=1&y=2", "https://example.org/z", "/up/x", "/back",
                                                  "/dir/caff%C3%A8%20x"], "links")
        try expectEqual(paths(references.resources).sorted(), ["/dir/1.png", "/dir/2.png", "/dir/4.png", "/dir/5.png", "/dir/6.png", "/dir/7.png",
                        "/dir/b.css", "/dir/c_1,w_2/3.png", "/dir/f.woff2", "/dir/s.css", "/i.ico"], "files")
        try expectEqual(paths(references.frames), ["https://video.example.org/v"], "frames")
        try expectEqual(html.warnings, ["Tag HTML non chiuso"], "the damage is reported")

        for (text, expected) in [("<", 0), ("<a", 0), ("<a href=\"x", 0), ("<!-- <a href=x>", 1), ("<title><a href=x>", 2), ("a<b <3 & <a href=x>", 1), ("\u{0}<a/>", 1)] {
            try expectEqual(WebsiteHTML(Data(text.utf8)).tags.count, expected, "«\(text)»")
        }
        let latin = WebsiteHTML(Data([0x3C, 0x74, 0x69, 0x74, 0x6C, 0x65, 0x3E, 0xE8, 0x3C, 0x2F, 0x74, 0x69, 0x74, 0x6C, 0x65, 0x3E]), contentType: "text/html; charset=iso-8859-1")
        try expectEqual(latin.title, "è", "the declared encoding is used")
        // Each of these would take minutes if a search were repeated from every tag.
        let start = Date()
        for piece in ["<a ", "<!--", "<title>", "<a href=\"", "<a b='"] { _ = WebsiteHTML(Data(String(repeating: piece, count: 200_000).utf8)) }
        try expect(Date().timeIntervalSince(start) < 20, "a hostile page is read in linear time")
    }

    // MARK: - SafeFetcher

    func test_fetcherRefusesBeforeAsking() throws {
        try withBench { bench in
            bench.addresses = ["www.example.com": "10.0.0.1"]
            let fetcher = SafeFetcher(hosts: ["example.com", "www.example.com", "127.0.0.1"], interval: 1, version: "9.9", boundary: bench.boundary)
            for address in ["http://example.com/", "https://example.org/", "https://example.com:8443/", "https://www.example.com/",
                            "https://example.com/config", "https://example.com/a/API/b", "https://example.com/%63onfig/x", "https://example.com/a%2Fapi%2Fb",
                            "https://example.com/%2561pi", "https://example.com/x/../api/", "https://example.com/api;v=1/x", "https://example.com/a%5Cconfig"] {
                guard case .refused = refusal({ _ = try fetcher.fetch(WebsiteURL(address)!) }) else { throw TestFailure.failed("not refused: \(address)") }
            }
            try expect(bench.server.requests.isEmpty, "nothing was asked")
            // The standard resolver and a literal loopback address: the default policy, nothing replaced.
            let strict = SafeFetcher(hosts: ["127.0.0.1"], interval: 0, version: "9.9")
            guard case .refused = refusal({ _ = try strict.fetch(WebsiteURL("https://127.0.0.1/")!) }) else { throw TestFailure.failed("loopback") }

            for path in ["apis", "configure", "about-config", "x?next=/api/"] {
                try expect(!SafeFetcher.isForbidden(WebsiteURL("https://example.com/" + path)!), "\(path) is an ordinary page")
            }
            bench.server.on("example.com/head", .html("body"))
            try expectEqual(try fetcher.fetch(WebsiteURL("https://example.com/head")!, method: .head).status, 200, "HEAD")
            try expectEqual(bench.server.requests.map(\.method), ["HEAD"], "sent as HEAD")
        }
    }

    func test_fetcherLimits() throws {
        try withBench { bench in
            bench.server.on("example.com/big", .file(String(repeating: "x", count: 3000), "text/plain"))
            bench.server.on("example.com/slow", .init(hangs: true))
            bench.server.on("example.com/hop", .redirect("https://example.com/big"))
            bench.server.on("example.com/locked", .status(401, ["WWW-Authenticate": "Basic realm=\"x\""]))
            func fetcher(_ limits: SafeFetcher.Limits) -> SafeFetcher {
                SafeFetcher(hosts: ["example.com"], interval: 1, version: "9.9", limits: limits, boundary: bench.boundary)
            }
            try FileManager.default.createDirectory(at: bench.root, withIntermediateDirectories: true)
            let file = bench.root.appendingPathComponent("file")
            let big = WebsiteURL("https://example.com/big")!
            let small = fetcher(.init(idle: 1, total: 2, siteBytes: 5000))
            try expectEqual(refusal { _ = try small.fetch(big, to: file, maxBytes: 2999) }, .tooLarge(2999), "one file too large")
            try expectEqual(try small.fetch(big, to: file, maxBytes: 3000).size, 3000, "exactly the limit")
            try expectEqual(refusal { _ = try small.fetch(big, to: file) }, .siteTooLarge(5000), "the whole site too large")
            try expect(small.isFull, "and it stays so")
            let other = fetcher(.init(idle: 1, total: 2))
            try expectEqual(refusal { _ = try other.fetch(WebsiteURL("https://example.com/slow")!, to: file) }, .timedOut, "timeout")
            let hop = try other.fetch(WebsiteURL("https://example.com/hop")!, to: file)
            try expectEqual([hop.status == 301, hop.location == "https://example.com/big"], [true, true], "a redirect is returned")
            try expectEqual(bench.count("example.com/big"), 3, "and never followed by itself")
            try expectEqual(try other.fetch(WebsiteURL("https://example.com/locked")!, to: file).status, 401, "no password is offered")
        }
    }

    // MARK: - A whole site

    func test_wholeSite() throws {
        try withBench { bench in
            let server = bench.server
            server.on("example.com/robots.txt", .file("User-agent: *\nDisallow: /secret\nSitemap: https://example.com/maps.xml", "text/plain"))
            server.on("example.com/maps.xml", .file("<sitemapindex><sitemap><loc>https://example.com/one.xml</loc></sitemap><sitemap><loc>https://example.org/other.xml</loc></sitemap></sitemapindex>", "application/xml"))
            server.on("example.com/one.xml", .file("<urlset><url><loc>http://www.example.com/from-map/</loc><image:image><image:loc>https://example.com/no</image:loc></image:image></url><url><loc>https://example.com/broken-map", "text/xml"))
            server.on("example.com/", .html("""
            <title>Home</title><a href=/About>A</a><a href=/about>a</a><a href="/caff%C3%A8">c</a><a href="/caffe\u{300}">d</a><a href=/gone>g</a>
            <a href=/old>o</a><a href=/away>w</a><a href=/secret/x>s</a><a href=/config/x>x</a><a href="/api/v1">y</a><a href="/%61pi/2">z</a><a href=/login>l</a>
            <a href=/report.pdf>r</a><a href=/download>f</a><a href=/page.pdf>p</a><a href=/loop>loop</a><a href="https://example.org/friend">e</a><a href="http://[bad">bad</a>
            <img src=/a.png><img src=/copy-of-a.jpg><img src=/lost.png><link rel=stylesheet href=/s.css><script src="https://cdn.example.org/lib.js"></script>
            <iframe src="https://video.example.org/1"></iframe><form action=/submit method=post></form>
            """, ["Set-Cookie": "session=1; Path=/"]))
            server.on("www.example.com/from-map/", .html("<title>Map</title>"))
            for path in ["About", "about", "caff%C3%A8", "caffe%CC%80", "new", "submit"] { server.on("example.com/" + path, .html("<title>\(path)</title><a href=/>h</a>")) }
            server.on("example.com/old", .redirect("/new"))
            server.on("example.com/away", .redirect("https://example.org/elsewhere", 302))
            server.on("example.com/login", .redirect("/config/login", 302))
            server.on("example.com/loop", .redirect("/loop/", 302))
            server.on("example.com/loop/", .redirect("/loop", 302))
            server.on("example.com/report.pdf", .file("pdf", "application/pdf"))
            server.on("example.com/download", .file("zip", "application/zip"))
            server.on("example.com/page.pdf", .html("<title>About the PDF</title>"))
            server.on("example.com/a.png", .file("same", "image/png"))
            server.on("example.com/copy-of-a.jpg", .file("same", "image/jpeg"))
            server.on("example.com/s.css", .file("@font-face{src:url(f.woff2)} a{background:url(/a.png)}", "text/css"))
            server.on("example.com/f.woff2", .file("font", "font/woff2"))

            let manifest = try bench.complete()
            try expect(manifest.complete, "a whole crawl")
            try expectEqual(bench.statuses, [
                "/": "ok", "/About": "ok", "/about": "ok", "/caff%C3%A8": "ok", "/caffe%CC%80": "ok", "/new": "ok", "/page.pdf": "ok",
                "https://www.example.com/from-map/": "ok", "/gone": "404", "/old": "redirect", "/login": "redirect", "/away": "offsite", "/loop": "error",
            ], "every address with its fate")
            let asked = server.asked
            try expectEqual(asked.filter { !$0.hasPrefix("example.com/") && !$0.hasPrefix("www.example.com/") }, [], "no other site was asked")
            for path in ["secret/x", "submit", "no", "config/login"] { try expectEqual(bench.count("example.com/" + path), 0, "never asked: \(path)") }
            for path in ["", "new", "a.png", "f.woff2", "lost.png"] { try expectEqual(bench.count("example.com/" + path), 1, "asked once: /\(path)") }

            let home = try bench.details("/")
            try expectEqual(home.embeds, ["https://cdn.example.org/lib.js", "https://video.example.org/1"], "third parties recorded")
            try expectEqual(home.assets.filter { $0.sha256 == nil }.map(\.url), ["https://example.com/lost.png", "https://example.com/page.pdf"], "what is missing is said")
            try expectEqual(bench.assets.map(\.ext).sorted(), ["css", "pdf", "png", "woff2", "zip"], "one file per content")
            let same = bench.assets.first { $0.ext == "png" }!
            try expectEqual(same.urls, ["https://example.com/a.png", "https://example.com/copy-of-a.jpg"], "both names of one image")
            try expectEqual(bench.assets.first { $0.ext == "zip" }!.uses.map(\.page), [WebsiteURL("https://example.com/")!.id], "a document knows who links it")

            let redirects = WebsiteJSON.read(WebsiteRedirectList.self, bench.archive.current.appendingPathComponent("site/redirects.json"))!.redirects
            try expectEqual(redirects, [
                .init(from: "https://example.com/away", to: "https://example.org/elsewhere", status: 302),
                .init(from: "https://example.com/login", to: "https://example.com/config/login", status: 302),
                .init(from: "https://example.com/old", to: "https://example.com/new", status: 301),
            ], "redirects")
            try expectEqual(try WebsiteTree.paths(in: bench.archive.current.appendingPathComponent("site/sitemap")).count, 2, "both sitemaps kept")
            try expect(FileManager.default.fileExists(atPath: bench.archive.current.path + "/site/robots.txt.txt"), "robots.txt kept")
        }
    }

    func test_aCrawlLeavesNothingOpen() throws {
        func crawl() throws -> Int32 {
            let bench = try Bench()
            defer { bench.close() }
            bench.server.on("example.com/", .html("<a href='/a'>a</a>"))
            bench.server.on("example.com/a", .html("a"))
            // Another program's connection, open and silent, must not outlive the server either.
            guard let idle = WebsiteExportTests.connect("127.0.0.1", bench.server.port) else { throw TestFailure.failed("no answer") }
            try bench.complete()
            return idle
        }
        close(try crawl())   // what the system opens once and keeps
        usleep(300_000)   // or leftovers of this first time would hide those of the second
        let before = BackupEndTests.openDescriptors().all
        let idle = try crawl()
        defer { close(idle) }
        try expectEqual(BackupEndTests.openDescriptors().all, before + 1, "only our end of the idle connection")
    }

    func test_unchangedSiteRewritesNothing() throws {
        try withBench { bench in
            bench.smallSite(4)
            bench.server.on("example.com/robots.txt", .file("User-agent: *", "text/plain"))
            bench.server.on("example.com/sitemap.xml", .file("<urlset><url><loc>https://example.com/3</loc></url></urlset>", "text/xml"))
            var visit = 0
            bench.server.on("example.com/2") { _ in
                visit += 1
                return .html("<script nonce=\"n\(visit)\"></script><img src=/2.png><a href=/gone>x</a>")
            }
            try bench.complete()
            var before = try bench.identities()
            usleep(20_000)
            try bench.complete()
            var after = try bench.identities()
            try expectEqual(visit, 2, "the site was read again")
            try expect(before.removeValue(forKey: "manifest.json") != after.removeValue(forKey: "manifest.json"), "a new manifest")
            try expectEqual(after, before, "every other file is the same file")
            try expectEqual(after.count, 5 * 2 + 4 + 5 + 4, "all of them compared")
        }
    }

    // MARK: - Politeness

    func test_paceIsRespected() throws {
        try withBench { bench in
            bench.smallSite(3)
            bench.server.on("example.com/1", .redirect("/2"))
            bench.rate = 0.5
            try bench.complete()
            try expectEqual(bench.times.count, bench.server.requests.count, "every request has a time")
            try expect(gaps(bench.times).allSatisfy { $0 == 2 }, "one every two seconds, redirects included: \(gaps(bench.times))")

            bench.times = []
            bench.server.on("example.com/robots.txt", .file("User-agent: *\nCrawl-delay: 9", "text/plain"))
            try bench.complete()
            try expect(gaps(bench.times).dropFirst().allSatisfy { $0 == 9 }, "the site asked for more: \(gaps(bench.times))")
        }
    }

    func test_tooManyRequests() throws {
        try withBench { bench in
            bench.smallSite(2)
            // Two refusals, then an answer; the count starts again after a success.
            var answers: [MockSiteServer.Response] = [.status(429), .status(429, ["Retry-After": "77"]), .status(503, ["Retry-After": "5"])]
            bench.server.on("example.com/1") { _ in answers.isEmpty ? .html("ok") : answers.removeFirst() }
            try bench.complete()
            let first = bench.server.asked.firstIndex(of: "example.com/1")!
            try expectEqual(Array(gaps(bench.times)[first..<first + 3]), [60, 77, 5], "its own answer, or one minute")

            bench.server.forget()
            bench.times = []
            var isBusy = true
            bench.server.on("example.com/2") { _ in isBusy ? .status(429) : .html("new") }
            let report = try bench.crawl()
            let refused = bench.server.asked.firstIndex(of: "example.com/2")!
            try expectEqual(Array(gaps(bench.times)[refused...]), [60, 120, 240, 480], "doubling")
            try expectEqual(bench.count("example.com/2"), 5, "five and no more")
            guard case .paused(.tooManyRequests(let until)) = report.outcome else { throw TestFailure.failed("\(report.outcome)") }
            try expectEqual(until.timeIntervalSince(bench.times.last!).rounded(), 900, "when to come back")
            try expect(report.message.contains("riprendi più tardi"), report.message)
            try expectEqual(bench.archive.currentManifest()?.pages, 3, "the last copy is untouched")

            isBusy = false
            bench.server.forget()
            bench.times = []
            try bench.complete()
            try expect(bench.times[0] >= until, "the wait is owed by the next run too")
            try expectEqual(bench.server.asked, ["example.com/robots.txt", "example.com/2"], "only what was missing")

            // A whole day is not waited standing still, and starting over does not cancel it.
            bench.server.on("example.com/2", .status(429, ["Retry-After": "86400"]))
            guard case .paused(.tooManyRequests) = try bench.crawl().outcome else { throw TestFailure.failed("not paused") }
            bench.server.forget()
            guard case .paused(.tooManyRequests) = try bench.crawl(.init(restart: true)).outcome else { throw TestFailure.failed("not paused") }
            try expect(bench.server.requests.isEmpty, "nothing asked before the time it gave")
        }
    }

    // MARK: - Interruptions

    func test_interruptedCrawlGoesOn() throws {
        try withBench { bench in
            bench.smallSite(6)
            var runs = 0
            while true {
                runs += 1
                bench.stopAfter = bench.times.count + 5
                let outcome = try bench.crawl().outcome
                if case .swapped(let manifest) = outcome { try expectEqual(manifest.pages, 7, "all pages"); break }
                try expectEqual(outcome, .paused(.cancelled), "stopped")
                try expect(bench.archive.currentManifest() == nil, "nothing published halfway")
                try expect(runs < 20, "it must end")
            }
            try expect(runs > 2, "really interrupted: \(runs)")
            for page in 1...6 { try expectEqual(bench.count("example.com/\(page).png"), 1, "image \(page) asked once") }
            for page in 1...6 { try expect(bench.count("example.com/\(page)") <= 2, "only the page in hand is asked again") }
            try expectEqual(bench.count("example.com/"), 1, "a finished page is never asked again")
            try expectEqual(bench.count("example.com/sitemap.xml"), 1, "nor the sitemap")
        }
    }

    func test_unreachableSite() throws {
        try withBench { bench in
            bench.smallSite(8)
            bench.limits = .init(idle: 1, total: 1)
            try bench.complete()
            var isDown = false
            let home = (1...8).map { "<a href='/\($0)'>\($0)</a>" }.joined()
            var homeVisits = 0
            bench.server.on("example.com/") { _ in
                homeVisits += 1
                defer { isDown = homeVisits == 1 }
                return isDown ? .status(502) : .html(home)
            }
            for page in 1...8 { bench.server.on("example.com/\(page)") { _ in isDown ? .status(500) : .html("<title>\(page)</title>") } }
            bench.server.forget()
            guard case .paused(.unreachable) = try bench.crawl().outcome else { throw TestFailure.failed("not paused") }
            try expect(bench.server.requests.count < 10, "a site that is down is left alone: \(bench.server.asked)")
            isDown = false
            homeVisits = 5
            let report = try bench.crawl()
            try expectEqual(report.failures, [], "what failed because the site was down is not a failure")
            try expectEqual(report.pages, 9, "all pages")

            // One page and one file broken for good: the rest goes on, the last copy of both is kept.
            bench.server.on("example.com/3", .init(hangs: true))
            bench.server.on("example.com/4", .html("<title>4</title><img src=/4.png><img src=/never.png>"))
            bench.server.on("example.com/4.png", .file("image 4", "image/png"))
            try bench.complete()
            bench.server.on("example.com/4.png", .status(404))
            let last = try bench.crawl()
            try expectEqual(last.pages, 9, "the page is carried over")
            try expectEqual(last.failures.map(\.url).sorted(), ["https://example.com/3", "https://example.com/4.png", "https://example.com/never.png"], "and reported")
            try expectEqual(last.failures.first { $0.url.hasSuffix("/3") }?.reason, "Il sito non ha risposto in tempo", "why")
            try expect(bench.assets.contains { $0.urls == ["https://example.com/4.png"] }, "an image the server lost stays")
            try expect(try bench.details("/4").assets.contains { $0.url.hasSuffix("/4.png") && $0.sha256 != nil }, "and the page still finds it")
        }
    }

    func test_nothingSavedStartsOver() throws {
        try withBench { bench in
            bench.server.on("example.com/robots.txt", .file("User-agent: *\nDisallow: /", "text/plain"))
            do { try bench.crawl(); try fail("a site closed to us gives nothing") } catch let error as WebsiteCrawlError {
                guard case .nothingSaved(let why) = error, why.contains("robots.txt") else { throw error }
            }
            try expectEqual(bench.server.asked, ["example.com/robots.txt"], "and is not asked")
            bench.smallSite(1)
            bench.server.on("example.com/robots.txt", .status(404))
            try expectEqual(try bench.complete().pages, 2, "the next crawl is not stuck")
        }
    }

    // MARK: - Limits

    func test_onlyAPath() throws {
        try withBench { bench in
            bench.server.on("example.com/", .html("<a href=/blog>b</a><a href=/blogroll>r</a><a href=/shop>s</a><img src=/logo.png>"))
            bench.server.on("example.com/blog", .html("<a href=/blog/a>a</a><a href=/blog/b>b</a><a href=/shop>s</a>"))
            bench.server.on("example.com/shop", .html("shop<a href=/old>o</a><img src=/shop.png>"))
            bench.server.on("example.com/old", .redirect("/shop"))
            for path in ["blog/a", "blog/b", "blogroll"] { bench.server.on("example.com/" + path, .html(path)) }
            for path in ["logo.png", "shop.png"] { bench.server.on("example.com/" + path, .file(path, "image/png")) }

            try expectEqual(try bench.complete(.init(only: "/blog/")).complete, false, "a first copy of one path is not the site")
            try expectEqual(bench.statuses, ["/blog": "ok", "/blog/a": "ok", "/blog/b": "ok"], "only that path")
            try expect(try bench.complete().complete, "now all of it")
            let everything = bench.statuses

            bench.server.forget()
            bench.server.on("example.com/shop", .html("changed"))
            bench.server.on("example.com/blog/a", .html("new text"))
            bench.server.on("example.com/blog/b", .status(410))
            let manifest = try bench.complete(.init(only: "/blog", acceptDrop: true))
            try expect(manifest.complete, "a complete copy stays complete")
            try expectEqual(manifest.assets, 2, "with the images of the other pages")
            try expectEqual(bench.statuses, everything.merging(["/blog/b": "removed"]) { $1 }, "the others are as they were")
            for path in ["shop", "blogroll", "logo.png"] { try expectEqual(bench.count("example.com/" + path), 0, "\(path) was not asked") }
            let redirects = WebsiteJSON.read(WebsiteRedirectList.self, bench.archive.current.appendingPathComponent("site/redirects.json"))!
            try expectEqual(redirects.redirects.count, 1, "nor the redirects forgotten")

            for path in ["blog", "//x", "/a?b", ""] {
                do { try bench.crawl(.init(only: path)); try fail("accepted «\(path)»") } catch WebsiteCrawlError.invalidPath { continue }
            }
            // A long crawl left halfway is not thrown away for a short one.
            bench.stopAfter = bench.times.count + 5
            try bench.crawl()
            bench.stopAfter = .max
            do { try bench.crawl(.init(only: "/blog")); try fail("progress lost") } catch WebsiteCrawlError.wholeCrawlInProgress {}
            try bench.complete(.init(only: "/blog", restart: true))
        }
    }

    func test_pageAndSizeLimits() throws {
        try withBench { bench in
            bench.smallSite(5)
            let first = try bench.complete(.init(maxPages: 3))
            try expectEqual([first.pages, first.assets], [3, 2], "three pages and their files")
            try expect(!first.complete, "and it says it is not everything")
            try expectEqual(try bench.complete().pages, 6, "then all")
            bench.server.on("example.com/1", .html("changed"))
            let limited = try bench.complete(.init(maxPages: 2))
            try expectEqual(limited.pages, 6, "pages beyond the limit are carried over, not removed")
            try expect(limited.complete, "nothing is missing")
            try expect(!bench.statuses.values.contains("removed"), "nothing removed")

            bench.limits.siteBytes = 200
            bench.server.on("example.com/2.png", .file(String(repeating: "x", count: 500), "image/png"))
            let full = try bench.crawl()
            try expectEqual(full.pages, 6, "a site too large ends in the same way")
            try expect(full.failures.contains { $0.url.hasSuffix("/2.png") }, "and names the file that did not fit")
            bench.limits = .init()
            try expectEqual(try bench.crawl().failures, [], "the next crawl counts from zero")
        }
    }

    func test_pagesNoLongerLinkedAreAsked() throws {
        try withBench { bench in
            bench.smallSite(3)
            try bench.complete()
            bench.server.on("example.com/", .html("<a href=/1>1</a>"))
            bench.server.on("example.com/3", .status(404))
            let report = try bench.crawl(.init(acceptDrop: true))
            try expectEqual(report.pages, 3, "a page nobody links is still there")
            try expectEqual(bench.statuses, ["/": "ok", "/1": "ok", "/2": "ok", "/3": "removed"], "only the one that answers 404 is gone")
        }
    }

    func test_refusedCopyCanBeAccepted() throws {
        try withBench { bench in
            bench.smallSite(4)
            try bench.complete()
            bench.server.on("example.com/4", .status(404))
            try expectEqual(try bench.crawl().outcome, .refusedDrop(previous: 5, found: 4), "too few pages")
            bench.server.forget()
            try expectEqual(try bench.complete(.init(acceptDrop: true)).pages, 4, "accepted")
            try expectEqual(bench.server.asked, ["example.com/robots.txt"], "without reading the site again")
        }
    }

    // MARK: - Adapter

    private struct PlatformAdapter: WebsiteAdapter {
        let name = "platform"
        let assetHosts: Set<String> = ["cdn.example.org", "inside.example.org", "closed.example.org"]
        let volatilePatterns = [#"rendered at (\d+)"#]
        func recognises(_ html: WebsiteHTML, page: WebsiteURL) -> Bool { html.tags.contains { $0["content"] == "Platform" } }
        func extraFiles(for page: WebsiteURL) -> [String: WebsiteURL] { ["raw.json.txt": page.resolve("?format=data")!] }
        func normalize(_ page: inout WebsitePageDetails, source: WebsitePageSource) {
            page.unknown = source.missing["raw.json.txt"].map { [.init(field: "data", reason: $0)] } ?? []
        }
    }

    func test_adapterHooks() throws {
        try withBench { bench in
            bench.adapters = [PlatformAdapter()]
            bench.addresses = ["inside.example.org": "192.168.1.1"]
            var time = 0
            bench.server.on("example.com/") { _ in
                time += 1
                return .html("""
                <meta name=generator content=Platform>rendered at \(time)<a href=/bad>b</a><a href=/none>n</a><img src="//cdn.example.org/a.png">
                <img src="https://cdn.example.org/hop"><img src="https://inside.example.org/router"><img src="https://cdn.example.org/private/x.png">
                <img src="https://closed.example.org/c.png"><img src="https://tracker.example.net/p.gif">
                """)
            }
            bench.server.on("example.com/?format=data", .file("{\"a\":1}", "application/json"))
            bench.server.on("example.com/bad", .html("bad"))
            bench.server.on("example.com/bad?format=data", .file("{\"a\":", "application/json"))
            bench.server.on("example.com/none", .html("none"))
            bench.server.on("cdn.example.org/robots.txt", .file("User-agent: *\nDisallow: /private", "text/plain"))
            bench.server.on("cdn.example.org/a.png", .file("a", "image/png"))
            bench.server.on("cdn.example.org/hop", .redirect("https://inside.example.org/secret", 302))
            bench.server.on("closed.example.org/robots.txt", .status(500))
            bench.server.on("closed.example.org/c.png", .file("c", "image/png"))

            let report = try bench.crawl()
            try expectEqual(bench.archive.currentManifest()?.adapter, "platform", "recognised")
            try expectEqual(bench.assets.flatMap(\.urls), ["https://cdn.example.org/a.png"], "files from its own hosts")
            try expect(!bench.server.asked.contains { $0.hasPrefix("inside.") || $0.hasPrefix("tracker.") }, "never a private address, never a stranger")
            for path in ["cdn.example.org/private/x.png", "closed.example.org/c.png"] { try expectEqual(bench.count(path), 0, "\(path) is not allowed") }
            let refused = report.failures.filter { $0.reason.contains("rete privata") }.map(\.url).sorted()
            try expectEqual(refused, ["https://cdn.example.org/hop", "https://inside.example.org/router"], "a redirect to a private address too")
            try expectEqual(try bench.details("/").embeds, ["https://tracker.example.net/p.gif"], "recorded only")
            try expectEqual(try bench.details("/bad").warnings, ["raw.json.txt non è JSON valido"], "broken data is kept and reported")
            try expectEqual(try bench.details("/none").unknown, [.init(field: "data", reason: .unavailable)], "missing data is said")

            let page = bench.archive.current.appendingPathComponent(WebsiteLayout.page(WebsiteURL("https://example.com/")!.id, "raw.html.txt"))
            let before = try Data(contentsOf: page)
            bench.stopAfter = bench.times.count + 6
            try bench.crawl()
            bench.stopAfter = .max
            try bench.complete()
            try expect(time >= 2, "read again")
            try expectEqual(try Data(contentsOf: page), before, "its volatile values are ignored, after a resume too")
        }
    }
}
