import AppKit
import Darwin
import WebKit

/// The pictures of the pages. The network is the mock server on 127.0.0.1, asked by nobody here
/// except the crawler and the page left free on purpose.
final class WebsiteScreenshotTests {
    private typealias Bench = WebsiteCrawlerTests.Bench

    /// Notes what it is asked and draws nothing.
    private final class FakeCamera: WebsiteCamera {
        var asked: [String] = []
        /// Pages (by a word they contain) that cannot be drawn; "" is every page.
        var broken: Set<String> = []
        var isStopped = false
        var stopAfter = Int.max
        var isCut = false

        func shoot(_ page: URL, on screen: WebsiteScreen, probe: WebsiteProbe?, isCancelled: @escaping () -> Bool) throws -> WebsiteShot {
            let html = try String(contentsOf: page, encoding: .utf8)
            let name = html.range(of: "(?<=<title>)[^<]*", options: .regularExpression).map { String(html[$0]) } ?? "blank"
            asked.append("\(name) \(screen)")
            if asked.count >= stopAfter { isStopped = true }
            if broken.contains(where: { html.contains($0) || $0.isEmpty }) { throw WebsiteCameraError.timedOut }
            return WebsiteShot(data: Data("\(html.count) \(screen)".utf8), width: 1, height: 1, isCut: isCut,
                               layout: .init(width: 1, height: 1), styles: screen == .desktop ? "\(html.count)" : nil)
        }
    }

    private func withBench(_ body: (Bench) throws -> Void) throws { try WebsiteCrawlerTests().withBench(body) }

    /// WebKit keeps a list of trackers in the home folder: here, a temporary one.
    func withWebKit(_ body: () throws -> Void) throws {
        guard CGSessionCopyCurrentDictionary() != nil else {
            print("  SKIP WebKit screenshots: no window server in this session")
            return
        }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("mb4d-webkit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let old = getenv("CFFIXED_USER_HOME").map { String(cString: $0) }
        setenv("CFFIXED_USER_HOME", home.path, 1)
        defer {
            if let old { setenv("CFFIXED_USER_HOME", old, 1) } else { unsetenv("CFFIXED_USER_HOME") }
            try? FileManager.default.removeItem(at: home)
        }
        try body()
    }

    /// Where pages to draw can be, without links on the way.
    private func withFolder(_ body: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mb4d shot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let real = realpath(folder.path, nil)!
        defer { free(real) }
        try body(URL(fileURLWithPath: String(cString: real), isDirectory: true))
    }

    private func png(_ color: NSColor, width: Int = 200, height: Int = 100) -> Data {
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        for x in 0..<width { for y in 0..<height { image.setColor(color, atX: x, y: y) } }
        return image.representation(using: .png, properties: [:])!
    }

    /// "red", "green", "blue", "white" or the three numbers.
    private func color(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) -> String {
        guard let found = image.colorAt(x: x, y: y) else { return "outside" }
        let rgb = [found.redComponent, found.greenComponent, found.blueComponent].map { Int(($0 * 255).rounded()) }
        let names: [(String, [Int])] = [("red", [255, 0, 0]), ("green", [0, 255, 0]), ("blue", [0, 0, 255]), ("white", [255, 255, 255])]
        return names.first { zip($0.1, rgb).allSatisfy { abs($0 - $1) < 12 } }?.0 ?? "\(rgb)"
    }

    private func shots(_ bench: Bench, _ path: String) -> [URL] {
        WebsiteScreen.allCases.map {
            bench.archive.current.appendingPathComponent(WebsiteLayout.page(WebsiteURL("https://example.com" + path)!.id, $0.file))
        }
    }

    // MARK: - The copy

    func test_copyNeedsNothingElse() throws {
        try withFolder { folder in
            let archive = folder.appendingPathComponent("archive"), target = folder.appendingPathComponent("copy")
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            var assets: [String: WebsiteAsset] = [:], listed: [WebsitePageDetails.Asset] = []
            func save(_ address: String, _ text: String, _ ext: String, _ type: String) throws -> String {
                let sha256 = WebsiteHash.hex(Data(text.utf8))
                let asset = WebsiteAsset(sha256: sha256, ext: ext, size: 1, contentType: type, urls: [], uses: [])
                let file = archive.appendingPathComponent(asset.path)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(text.utf8).write(to: file)
                assets[sha256] = asset
                listed.append(.init(url: address, sha256: sha256))
                return sha256
            }
            let image = try save("https://example.com/img/a.png", "a", "png", "image/png")
            let script = try save("https://example.com/site.js", "js", "bin", "text/javascript")
            let film = try save("https://example.com/film.mp4", "film", "mp4", "video/mp4")
            let css = try save("https://example.com/css/site.css",
                               "@import 'site.css'; a{background:url(../img/a.png)} b{background:url('https://cdn.example.org/x.png')}", "css", "text/css")
            listed.append(.init(url: "https://example.com/lost.png", sha256: nil))

            // A comment left open before the page would hide the policy, if it were kept.
            let html = WebsiteHTML(Data("""
            <!-- <!doctype html> --><!-- x ><html><head><base href="/deep/"><meta http-equiv="refresh" content="0;url=https://example.org">
            <link rel="stylesheet" href="/css/site.css" integrity="sha256-x" crossorigin><link rel="preconnect" href="https://cdn.example.org">
            <link rel=stylesheet href=https://fonts.example.org/f.css><script src="/site.js"></script>
            <script src="https://tracker.example.org/t.js">fallback()</script><style>i{background:url("../img/a.png")}</style></head>
            <body style="background:url(/img/a.png)"><img data-src="/img/a.png" loading=lazy alt='"q" & <b>'><img src="/lost.png">
            <img srcset="/img/a.png 100w, https://cdn.example.org/b.png 200w"><iframe src="https://video.example.org/1" srcdoc="<p>" width=300></iframe>
            <video src="/film.mp4" poster="/img/a.png"><source src="/film.mp4"></video><a href="https://example.org/">link</a><p>Testo à</p>
            """.utf8).dropFirst(0))
            var page = WebsitePageDetails(url: WebsiteURL("https://example.com/p")!, html: html,
                                          references: WebsiteReferences(html, base: WebsiteURL("https://example.com/p")!))
            page.assets = listed
            let (index, copy) = try WebsiteRenderCopy.write(page, html, assets: assets, archive: archive, to: target)
            let text = try String(contentsOf: index, encoding: .utf8)
            let local = target.appendingPathComponent(image + ".png").absoluteString

            try expect(text.replacingOccurrences(of: "\u{FEFF}", with: "").hasPrefix("<!doctype html><meta http-equiv=\"Content-Security-Policy\""), "policy first: \(text.prefix(80))")
            for gone in ["refresh", "cdn.example.org", "fonts.example.org", "tracker.example.org", "video.example.org", "<base", "integrity",
                         "crossorigin", "loading", "srcdoc", "film.mp4", "/lost.png", "fallback()"] {
                try expect(!text.contains(gone), "«\(gone)» is still there")
            }
            for part in ["src=\"\(local)\"", "srcset=\"\(local) 100w\"", "poster=\"\(local)\"", "url(\"\(local)\")", "url(&quot;\(local)&quot;)",
                         script + ".js", css + ".css", "alt=\"&quot;q&quot; &amp; &lt;b&gt;\"", "<a href=\"https://example.org/\">", "Testo à", "width=\"300\""] {
                try expect(text.contains(part), "«\(part)» is missing from \(text)")
            }
            let sheet = try String(contentsOf: target.appendingPathComponent(css + ".css"), encoding: .utf8)
            try expect(sheet.contains("url(\"\(local)\")") && !sheet.contains("example.org") && sheet.contains(css + ".css"), "style sheet: \(sheet)")
            try expectEqual(copy.leftOut, ["cdn.example.org", "fonts.example.org", "tracker.example.org", "video.example.org"], "who is missing")
            try expect(copy.hasMedia && !FileManager.default.fileExists(atPath: target.path + "/\(film).mp4"), "films are left out")
            try expectEqual(try String(contentsOf: archive.appendingPathComponent(assets[css]!.path), encoding: .utf8).contains("'site.css'"), true, "the archive is not touched")
        }
    }

    func test_lazyImagesAreShown() throws {
        try withFolder { folder in
            let archive = folder.appendingPathComponent("archive"), target = folder.appendingPathComponent("copy")
            var assets: [String: WebsiteAsset] = [:]
            var listed: [WebsitePageDetails.Asset] = [.init(url: "https://cdn.example.org/lost.png", sha256: nil)]
            for name in ["photo", "small", "wait"] {
                let asset = WebsiteAsset(sha256: WebsiteHash.hex(Data(name.utf8)), ext: "png", size: 1, contentType: "image/png", urls: [], uses: [])
                let file = archive.appendingPathComponent(asset.path)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(name.utf8).write(to: file)
                assets[asset.sha256] = asset
                listed.append(.init(url: "https://cdn.example.org/\(name).png", sha256: asset.sha256))
            }
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            func local(_ name: String) -> String { target.appendingPathComponent(WebsiteHash.hex(Data(name.utf8)) + ".png").absoluteString }
            let (photo, small) = (local("photo"), local("small")), cdn = "https://cdn.example.org", shown = "class=\"loaded lazyloaded\""
            let cases: [(html: String, has: [String], hasNot: [String])] = [
                ("<img data-src='\(cdn)/photo.png' data-image='\(cdn)/photo.png' loading=lazy>", [" src=\"\(photo)\"", shown], ["loading"]),
                ("<img data-image='\(cdn)/photo.png'>", [" src=\"\(photo)\"", shown], []),
                ("<img data-src='\(cdn)/lost.png' data-image='\(cdn)/photo.png'>", [" src=\"\(photo)\"", shown], []),
                ("<img src='\(cdn)/wait.png' data-src='\(cdn)/photo.png'>", [" src=\"\(photo)\""], []),
                ("<img src='data:image/gif;base64,AA' data-src='\(cdn)/photo.png'>", [" src=\"\(photo)\""], []),
                ("<img class='thumb lazyload' data-srcset='\(cdn)/small.png 100w, \(cdn)/lost.png 900w'>",
                 [" srcset=\"\(small) 100w\"", "class=\"thumb loaded lazyloaded\""], []),
                ("<picture><source data-srcset='\(cdn)/small.png 100w'></picture>", [" srcset=\"\(small) 100w\""], ["class"]),
                // Not in the archive: nothing to show, and nobody to ask.
                ("<img data-src='\(cdn)/lost.png' class=thumb>", ["class=\"thumb\""], [" src=", " srcset="]),
                ("<img src='\(cdn)/photo.png' class=thumb>", [" src=\"\(photo)\"", "class=\"thumb\""], []),
            ]
            for test in cases {
                let html = WebsiteHTML(Data("<html><body>\(test.html)".utf8)), url = WebsiteURL("https://example.com/")!
                var page = WebsitePageDetails(url: url, html: html, references: WebsiteReferences(html, base: url))
                page.assets = listed
                try FileManager.default.removeItem(at: target)
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                let index = try WebsiteRenderCopy.write(page, html, assets: assets, archive: archive, to: target).index
                let text = try String(contentsOf: index, encoding: .utf8).components(separatedBy: "<body>").last!
                try expect(test.has.allSatisfy(text.contains) && !test.hasNot.contains(where: text.contains) && !text.contains("example.org"),
                           "\(test.html) became \(text)")
            }
        }
    }

    // MARK: - When

    func test_onlyChangedPagesAreTakenAgain() throws {
        try withBench { bench in
            bench.smallSite(2)
            let camera = FakeCamera()
            var opened = 0
            bench.camera = { _ in opened += 1; return camera }
            try expectEqual(try bench.crawl().screenshots, .init(taken: 6), "three pages, two screens")
            try expectEqual(try bench.details("/1").unknown.filter { $0.field.hasPrefix("screenshots") }, [], "nothing to say")
            let before = try bench.identities()

            camera.asked = []
            try expectEqual(try bench.crawl().screenshots, .init(kept: 6), "nothing changed")
            try expectEqual(opened, 1, "WebKit is not even started")
            var after = try bench.identities()
            try expect(before.filter { $0.key != "manifest.json" } == after.filter { $0.key != "manifest.json" }, "same files, same dates")

            // An image of a page, and the text of another.
            bench.server.on("example.com/1.png", .file("new image", "image/png"))
            bench.server.on("example.com/2", .html("<title>Page 2 new</title><img src=/2.png>"))
            try expectEqual(try bench.crawl().screenshots, .init(taken: 4, kept: 2), "two pages changed")
            try expectEqual(camera.asked, ["Page 1 desktop", "Page 1 mobile", "Page 2 new desktop", "Page 2 new mobile"], "only those")

            // Without pictures: the good ones stay, an old one never stands for a new page.
            bench.server.on("example.com/2", .html("<title>Page 2 newer</title>"))
            try expectEqual(try bench.crawl(.init(screenshots: false)).screenshots, .init(kept: 4), "kept")
            after = try bench.identities()
            try expect(shots(bench, "/1").allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "kept")
            try expect(shots(bench, "/2").allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "no old picture")
            try expectEqual(try bench.details("/2").unknown.filter { $0.field.hasPrefix("screenshots") },
                            [.init(field: "screenshots.desktop", reason: .notTaken), .init(field: "screenshots.mobile", reason: .notTaken)], "said")
            try expectEqual(try bench.crawl(.init(only: "/1")).screenshots, .init(kept: 2), "one path: the other pages are not looked at")
            try expectEqual(try bench.crawl().screenshots, .init(taken: 2, kept: 4), "taken at the next occasion")
            try expect(try !bench.details("/2").unknown.contains { $0.field.hasPrefix("screenshots") }, "no longer missing")
        }
    }

    func test_oldPNGsAreReplacedAndCutsAreSaid() throws {
        try withBench { bench in
            bench.server.on("example.com/", .html("<title>Home</title>"))
            let camera = FakeCamera()
            camera.isCut = true
            bench.camera = { _ in camera }
            try bench.complete()
            let cut = ["Immagine della pagina tagliata (desktop): solo i primi 1 punti", "Immagine della pagina tagliata (mobile): solo i primi 1 punti"]
            try expectEqual(try bench.details("/").warnings, cut, "said in the page")
            try expect(try bench.details("/").unknown.contains(.init(field: "screenshots.bottom", reason: .omitted)), "and among what is missing")
            try expectEqual(try bench.crawl().screenshots, .init(kept: 2), "unchanged")
            try expectEqual(try bench.details("/").warnings, cut, "said once")

            // A copy made when the pictures were PNG.
            let staging = try WebsiteStaging(archive: bench.archive, siteURL: "https://example.com/")
            let id = WebsiteURL("https://example.com/")!.id
            try staging.carryPage(id)
            for screen in WebsiteScreen.allCases { try staging.write(Data("old".utf8), to: WebsiteLayout.page(id, screen.oldFile)) }
            _ = try WebsiteScreenshots.take(Array(staging.progress.pages.values), in: staging, camera: { _ in camera }, isCancelled: { false })
            let files = try FileManager.default.contentsOfDirectory(atPath: bench.archive.staging.path + "/pages/" + id).filter { $0.hasPrefix("shot") }
            try expectEqual(files.sorted(), ["shot-desktop.jpg", "shot-mobile.jpg"], "one picture for each screen")
        }
    }

    func test_failuresAreWarnings() throws {
        try withBench { bench in
            bench.smallSite(3)
            let camera = FakeCamera()
            camera.broken = ["Page 2"]
            bench.camera = { _ in camera }
            let report = try bench.crawl()
            guard case .swapped(let manifest) = report.outcome else { throw TestFailure.failed("a picture stopped the copy") }
            try expect(manifest.complete && report.failures.isEmpty, "the copy is whole")
            try expectEqual(report.screenshots, .init(taken: 6, failed: 2), "counted")
            try expect(manifest.warnings?.contains { $0.contains("non riuscite: 2") } == true, "\(manifest.warnings ?? [])")
            let page = try bench.details("/2")
            try expectEqual(page.warnings, ["Immagine della pagina non riuscita (desktop): tempo scaduto", "Immagine della pagina non riuscita (mobile): tempo scaduto"], "why")
            try expectEqual(page.unknown.filter { $0.field.hasPrefix("screenshots") }.map(\.reason), [.unavailable, .unavailable], "unknown")

            camera.broken = []
            try expectEqual(try bench.crawl().screenshots, .init(taken: 2, kept: 6), "tried again")
            try expectEqual(try bench.details("/2").warnings, [], "and the warning is gone")

            // Nothing works any more: stop soon, not after the time limit of every page.
            for page in 1...3 { bench.server.on("example.com/\(page)", .html("<title>New \(page)</title>")) }
            bench.smallSiteHome(9)
            camera.broken = [""]
            camera.asked = []
            let broken = try bench.crawl()
            try expectEqual(camera.asked.count, 7, "three pages and a blank one: \(camera.asked)")
            try expect(broken.warnings.contains { $0.contains("non fatte tutte: tempo scaduto") }, "\(broken.warnings)")

            bench.camera = { _ in throw WebsiteCameraError.noWindowServer }
            try expect(try bench.crawl().warnings.contains { $0.contains("nessuna sessione grafica") }, "no screen, still a copy")
        }
    }

    func test_stopsBetweenPagesAndGoesOn() throws {
        try withBench { bench in
            bench.smallSite(3)
            let camera = FakeCamera()
            camera.stopAfter = 4
            bench.camera = { _ in camera }
            bench.isStopped = { camera.isStopped }
            try expectEqual(try bench.crawl().outcome, .paused(.cancelled), "stopped")
            try expect(bench.archive.currentManifest() == nil, "nothing half-made is published")
            let first = camera.asked
            (camera.isStopped, camera.stopAfter) = (false, .max)
            bench.server.forget()
            try expectEqual(try bench.crawl().screenshots, .init(taken: 4, kept: 4), "the rest")
            try expectEqual(Set(first + camera.asked.dropFirst(first.count)).count, 8, "none twice")
            try expectEqual(bench.server.asked, ["example.com/robots.txt"], "no page asked again")
        }
    }

    func test_fullDiskStopsPictures() throws {
        try withBench { bench in
            bench.smallSite(1)
            try bench.complete()
            let staging = try WebsiteStaging(archive: bench.archive, siteURL: "https://example.com/")
            for id in staging.currentPages.keys { try staging.carryPage(id) }
            let pages = Array(staging.progress.pages.values)
            let stage = try WebsiteScreenshots.take(pages, in: staging, camera: { _ in throw TestFailure.failed("opened") }, isCancelled: { false },
                                                    freeBytes: { _ in WebsiteScreenshots.minimumFreeBytes - 1 })
            try expectEqual(stage.problem, "poco spazio libero sul disco", "said")
            try expectEqual(stage.counts, .init(), "none taken")
        }
    }

    // MARK: - The real renderer

    func test_archivedPageIsDrawn() throws {
        try withWebKit {
            try withBench { bench in
                bench.camera = { try WebsiteRenderer(folder: $0) }
                bench.server.on("example.com/", .html("""
                <!doctype html><html><head><title>Home</title><link rel=stylesheet href=/site.css><script src=/site.js></script>
                <script src=https://tracker.example.org/t.js></script></head><body>
                <div id=bar></div><div id=side></div><div class=screen></div><img class=photo data-src=/red.png width=200 height=100 loading=lazy>
                <div id=drawn></div><img id=lost src=/lost.png><div class=tall></div><div class=end></div></body></html>
                """))
                bench.server.on("example.com/site.css", .file("""
                body{margin:0} img{display:block} .photo:not(.loaded){opacity:0} @keyframes enter{from{opacity:0}}
                #bar{position:fixed;top:0;left:0;width:100%;height:20px;background:#0f0}
                #side{position:sticky;top:0;height:30px;background:#0f0} .screen{height:100vh}
                #drawn{height:50px} .tall{height:3000px} .end{animation:enter 60s;height:40px;background:#00f}
                """, "text/css"))
                // Changes the page only if scripts, animation frames and "it came into view" all work.
                bench.server.on("example.com/site.js", .file("""
                addEventListener('load', () => requestAnimationFrame(() => new IntersectionObserver(seen => {
                    if (seen.some(e => e.isIntersecting)) drawn.style.background = '#00f' }).observe(drawn)))
                """, "text/javascript"))
                let image = png(.init(deviceRed: 1, green: 0, blue: 0, alpha: 1))
                bench.server.on("example.com/red.png", MockSiteServer.Response(headers: ["Content-Type": "image/png"], body: image))
                try expectEqual(try bench.crawl().screenshots, .init(taken: 2), "both screens")

                for (file, screen) in zip(shots(bench, "/"), WebsiteScreen.allCases) {
                    let data = try Data(contentsOf: file)
                    try expectEqual(Array(data.prefix(3)), [0xFF, 0xD8, 0xFF], "a JPEG")
                    guard let shot = NSBitmapImageRep(data: data) else { throw TestFailure.failed("not a picture: \(screen)") }
                    let view = Int(screen.size.height), page = view + 30 + 100 + 50 + 3000 + 40
                    try expectEqual(shot.pixelsWide, screen == .desktop ? 1440 : 390, "width on \(screen)")
                    try expect((page...page + 40).contains(shot.pixelsHigh), "the whole page on \(screen): \(shot.pixelsHigh), not \(page)")
                    try expectEqual(color(shot, 100, 10), "green", "fixed bar on top")
                    for y in stride(from: view, to: shot.pixelsHigh, by: view) where y > view + 200 && y < shot.pixelsHigh - 80 {
                        try expectEqual(color(shot, 100, y + 5), "white", "and only there (\(screen), \(y))")
                    }
                    try expectEqual(color(shot, 100, view + 30 + 50), "red", "the lazy image, transparent until it is loaded")
                    try expectEqual(color(shot, 100, view + 30 + 100 + 25), "blue", "the site's own script")
                    try expectEqual(color(shot, 100, shot.pixelsHigh - 20), "blue", "the end of the page, and of its animation")
                }
                let details = try bench.details("/")
                try expectEqual(details.screenshots?.desktop?.width, 1440, "recorded")
                try expectEqual(details.screenshots?.leftOut, ["tracker.example.org"], "third party")
                try expectEqual(details.unknown.filter { $0.field.hasPrefix("screenshots") },
                                [.init(field: "screenshots.images", reason: .script), .init(field: "screenshots.thirdParty", reason: .thirdParty)], "what they lack")
                let before = try bench.identities()
                try expectEqual(try bench.crawl().screenshots, .init(kept: 2), "unchanged")
                try expect(shots(bench, "/").allSatisfy { url in
                    let path = String(url.path.dropFirst(bench.archive.current.path.count + 1))
                    return before[path] != nil && before[path] == (try? bench.identities())?[path]
                }, "same file, same date")
            }
        }
    }

    /// Counts the packets that reach a UDP port of this Mac.
    private final class PacketCounter {
        let port: UInt16
        private let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        init() throws {
            var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let descriptor = descriptor
            let isReady = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0 }
            }
            guard isReady, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else { throw TestFailure.failed("UDP port") }
            port = UInt16(bigEndian: address.sin_port)
        }
        deinit { close(descriptor) }
        func count() -> Int {
            var buffer = [UInt8](repeating: 0, count: 2048), found = 0
            while recv(descriptor, &buffer, buffer.count, 0) > 0 { found += 1 }
            return found
        }
    }

    func test_pagesCannotReachTheNetwork() throws {
        try withWebKit {
            let server = try MockSiteServer(), packets = try PacketCounter()
            defer { server.stop() }
            let site = "http://127.0.0.1:\(server.port)/@example.com"
            let attack = """
            <!doctype html><body style="margin:0;background:#0f0"><form id=f method=post action="\(site)/form"><input name=a value=b></form>
            <img src="\(site)/static.png"><link rel=stylesheet href="\(site)/static.css"><iframe src="\(site)/frame"></iframe>
            <script>
            const site = '\(site)', attempt = f => { try { const r = f(); if (r && r.catch) r.catch(() => {}) } catch {} };
            attempt(() => fetch(site + '/fetch', { method: 'POST', body: 'x', mode: 'no-cors' }));
            attempt(() => { const x = new XMLHttpRequest(); x.open('GET', site + '/xhr'); x.send() });
            attempt(() => { new Image().src = site + '/beacon.gif' });
            attempt(() => navigator.sendBeacon(site + '/beacon', 'x'));
            attempt(() => new WebSocket(site.replace('http', 'ws') + '/socket'));
            attempt(() => new EventSource(site + '/events'));
            attempt(() => new Worker(URL.createObjectURL(new Blob(["fetch('" + site + "/worker')"]))));
            for (const rel of ['preconnect', 'prefetch', 'stylesheet']) attempt(() => {
                const l = document.createElement('link'); l.rel = rel; l.href = site + '/' + rel; document.head.append(l) });
            const call = w => { const p = new w.RTCPeerConnection({ iceServers: [{ urls: 'stun:127.0.0.1:\(packets.port)' }] });
                p.createDataChannel('x'); return p.createOffer().then(o => p.setLocalDescription(o)) };
            attempt(() => call(window));
            attempt(() => { const i = document.createElement('iframe'); document.body.append(i); return call(i.contentWindow) });
            setTimeout(() => attempt(() => f.submit()), 100);
            setTimeout(() => attempt(() => open(site + '/window')), 200);
            setTimeout(() => attempt(() => { location.href = site + '/away' }), 300);
            </script></body>
            """
            try withFolder { folder in
                let page = folder.appendingPathComponent("page", isDirectory: true)
                try FileManager.default.createDirectory(at: page, withIntermediateDirectories: true)
                let index = page.appendingPathComponent("index.html")
                try Data(attack.utf8).write(to: index)

                // A page left free, or the silence below would prove nothing.
                try MainActor.assumeIsolated { try autoreleasepool {
                    let configuration = WKWebViewConfiguration()
                    configuration.websiteDataStore = .nonPersistent()
                    let free = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 400), configuration: configuration)
                    free.loadFileURL(index, allowingReadAccessTo: page)
                    let end = Date().addingTimeInterval(15)
                    var sent = 0
                    while Date() < end, sent == 0 || !server.asked.contains("example.com/fetch") {
                        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
                        sent += packets.count()
                    }
                    free.stopLoading()
                    try expect(server.asked.contains("example.com/fetch") && sent > 0, "the attack works when nothing stops it: \(server.asked), \(sent) packets")
                } }
                RunLoop.main.run(until: Date().addingTimeInterval(1))

                // As it is, then as the crawler prepares it: each defence must be enough without the others.
                let html = WebsiteHTML(Data(attack.utf8)), url = WebsiteURL("https://example.com/")!
                let details = WebsitePageDetails(url: url, html: html, references: WebsiteReferences(html, base: url))
                let prepared = folder.appendingPathComponent("prepared", isDirectory: true)
                try FileManager.default.createDirectory(at: prepared, withIntermediateDirectories: true)
                let copy = try WebsiteRenderCopy.write(details, html, assets: [:], archive: folder, to: prepared).index
                let camera = try WebsiteRenderer(folder: folder)
                for target in [index, copy] {
                    server.forget()
                    _ = packets.count()
                    for screen in WebsiteScreen.allCases {
                        let shot = try camera.shoot(target, on: screen, isCancelled: { false })
                        try expectEqual(NSBitmapImageRep(data: shot.data).map { color($0, 5, $0.pixelsHigh - 5) }, "green", "still the page itself")
                    }
                    RunLoop.main.run(until: Date().addingTimeInterval(1.5))
                    try expectEqual(server.asked, [], "requests from \(target.deletingLastPathComponent().lastPathComponent)")
                    try expectEqual(packets.count(), 0, "packets")
                }
            }
        }
    }

    func test_aPictureLeavesNothingOpen() throws {
        try withWebKit {
            try withFolder { folder in
                let index = folder.appendingPathComponent("index.html")
                try Data("<!doctype html><body style='margin:0;height:2000px;background:#00f'>".utf8).write(to: index)
                func shoot() throws { _ = try WebsiteRenderer(folder: folder).shoot(index, on: .desktop, isCancelled: { false }) }
                try shoot()   // what WebKit and Metal open once and keep
                let before = BackupEndTests.openDescriptors().all
                try shoot()
                try expectEqual(BackupEndTests.descriptors { $0.all <= before }.all, before, "open descriptors after a picture")
            }
        }
    }

    func test_filesOutsideTheCopyAreNotRead() throws {
        try withWebKit {
            try withFolder { folder in
                let page = folder.appendingPathComponent("copies/page", isDirectory: true)
                try FileManager.default.createDirectory(at: page, withIntermediateDirectories: true)
                let red = png(.init(deviceRed: 1, green: 0, blue: 0, alpha: 1))
                try red.write(to: folder.appendingPathComponent("outside.png"))
                try red.write(to: page.appendingPathComponent("inside.png"))
                let index = page.appendingPathComponent("index.html")
                try Data("<!doctype html><body style='margin:0'><img src=inside.png><img src=../../outside.png>".utf8).write(to: index)
                let shot = try WebsiteRenderer(folder: folder.appendingPathComponent("copies", isDirectory: true)).shoot(index, on: .desktop, isCancelled: { false })
                try expectEqual(shot.imagesNotLoaded, 1, "only the one in the folder")
                try expectEqual(NSBitmapImageRep(data: shot.data).map { color($0, 50, 50) }, "red", "which is drawn")
            }
        }
    }

    private func webProcesses() -> Set<String> {
        let list = Shell.run("/bin/ps", ["-axo", "pid=,comm="]).stdout.split(separator: "\n").filter { $0.hasSuffix("com.apple.WebKit.WebContent") }
        return Set(list.compactMap { $0.split(separator: " ").first.map(String.init) })
    }

    func test_aPageThatNeverEndsIsGivenUp() throws {
        try withWebKit {
            try withFolder { folder in
                func page(_ name: String, _ html: String) throws -> URL {
                    let page = folder.appendingPathComponent(name, isDirectory: true)
                    try FileManager.default.createDirectory(at: page, withIntermediateDirectories: true)
                    try Data(html.utf8).write(to: page.appendingPathComponent("index.html"))
                    return page.appendingPathComponent("index.html")
                }
                let camera = try WebsiteRenderer(folder: folder, limits: .init(load: 1.5, settle: 1, answer: 1.5, height: 2000))
                var seen: Set<String> = []
                let start = Date(), others = webProcesses()
                do {
                    _ = try camera.shoot(page("stuck", "<!doctype html><p>x<script>for (;;) {}</script>"), on: .desktop, isCancelled: { [self] in
                        if seen.isEmpty, Date().timeIntervalSince(start) > 1 { seen = webProcesses() }
                        return false
                    })
                    throw TestFailure.failed("a picture of a page that never ends")
                } catch let error as WebsiteCameraError { try expectEqual(error, .timedOut, "given up") }
                try expect(Date().timeIntervalSince(start) < 8, "in time")
                // Its process must end too, or it keeps a processor busy for the rest of the copy. Another
                // app may open a page meanwhile: enough that one of the new ones is gone.
                let mine = seen.subtracting(others), end = Date().addingTimeInterval(10)
                try expect(!mine.isEmpty, "the process of the page was seen")
                while Date() < end, mine.isSubset(of: webProcesses()) { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
                try expect(!mine.isSubset(of: webProcesses()), "the stuck page is still running")
                do {
                    _ = try camera.shoot(page("stopped", "<!doctype html><p>x"), on: .desktop, isCancelled: { true })
                    throw TestFailure.failed("not stopped")
                } catch let error as WebsiteCameraError { try expectEqual(error, .cancelled, "stopped") }
                // The next page is not affected; one without an end is cut.
                let shot = try camera.shoot(page("long", "<!doctype html><body style='margin:0;height:9000px;background:#00f'>"), on: .mobile, isCancelled: { false })
                try expect(shot.isCut && shot.height == 2000, "cut at the limit: \(shot.height)")
                try expectEqual(NSBitmapImageRep(data: shot.data).map { color($0, 5, 1995) }, "blue", "drawn to the end")
            }
        }
    }
}
