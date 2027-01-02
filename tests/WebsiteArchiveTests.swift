import Darwin
import Foundation

final class WebsiteArchiveTests {
    // MARK: - Helpers

    private let siteURL = "https://www.example.com/"
    private let openGate = WebsiteSwapGate(backupIsRunning: { false }, wait: { _ in })

    private func withArchive(_ body: (WebsiteArchive) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mb4d-website-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try body(WebsiteArchive(siteID: WebsiteURL(siteURL)!.id, root: root))
    }

    private func url(_ page: Int) -> String { "https://www.example.com/page-\(page)" }

    private func addPage(_ page: Int, to staging: WebsiteStaging, text: String = "text", nonce: String = "n") throws {
        let record = WebsitePage(url: url(page))!
        try staging.write(Data("<p nonce=\"\(nonce)\">\(text) \(page)</p>".utf8), to: WebsiteLayout.page(record.id, WebsiteLayout.rawHTML))
        try staging.write(Data("{\"page\":\(page)}".utf8), to: WebsiteLayout.page(record.id, "page.json"))
        try staging.storeAsset(Data("image \(page)".utf8), url: "https://images.example.org/\(page).png",
                               contentType: "image/png", ext: "PNG", use: .init(page: record.id, block: "b1"))
        try staging.record(record)
    }

    @discardableResult
    private func crawl(_ archive: WebsiteArchive, pages: Range<Int>, text: String = "text", nonce: String = "n",
                       day: TimeInterval = 0, acceptDrop: Bool = false, gate: WebsiteSwapGate? = nil) throws -> WebsiteStaging.Outcome {
        let staging = try WebsiteStaging(archive: archive, siteURL: siteURL, now: { Date(timeIntervalSince1970: 1_800_000_000 + day * 86_400) })
        for page in pages { try addPage(page, to: staging, text: text, nonce: nonce) }
        return try staging.finish(adapter: "generic", toolVersion: "test", acceptDrop: acceptDrop, gate: gate ?? openGate)
    }

    private struct Identity: Equatable { let inode: UInt64; let seconds: Int; let nanoseconds: Int }

    private func identities(_ folder: URL) throws -> [String: Identity] {
        var result: [String: Identity] = [:]
        for path in try WebsiteTree.paths(in: folder) {
            var info = stat()
            guard lstat(folder.path + "/" + path, &info) == 0 else { throw TestFailure.failed("lstat \(path)") }
            result[path] = Identity(inode: UInt64(info.st_ino), seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
        }
        return result
    }

    private func expectSwapped(_ outcome: WebsiteStaging.Outcome) throws {
        guard case .swapped = outcome else { throw TestFailure.failed("expected a swap, got \(outcome)") }
    }

    private func expectError(_ expected: WebsiteArchiveError, _ body: () throws -> Void) throws {
        do { try body() } catch let error as WebsiteArchiveError {
            try expectEqual(error, expected, "wrong error")
            return
        }
        try fail("expected \(expected)")
    }

    private func load(_ toml: String) throws -> Config {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".toml")
        defer { try? FileManager.default.removeItem(at: file) }
        try toml.write(to: file, atomically: true, encoding: .utf8)
        return try Config.load(from: file)
    }

    private func saved(_ config: Config) throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".toml")
        defer { try? FileManager.default.removeItem(at: file) }
        try config.save(to: file)
        return try String(contentsOf: file, encoding: .utf8)
    }

    // MARK: - Config

    func test_configRoundTrip() throws {
        let config = try load("""
        [source]
        paths = ["~/data"]
        [website.zeta] # a comment
        url = "https://www.example.com/a#b"
        rate = 0.1
        schedule = "monthly"
        enabled = false
        robots = "owner-override"
        [website.defaults]
        [website.whole]
        url = "https://example.org"
        rate = 1
        [website.not valid!]
        url = "http://example.org/\\"quoted\\""
        rate = -3
        schedule = "sometimes"
        robots = "ignore"
        [retention]
        hourly = 12
        """)
        try expectEqual(config.websites, [
            WebsiteConfig(name: "zeta", url: "https://www.example.com/a#b", rate: 0.1, schedule: "monthly", enabled: false, robots: "owner-override"),
            WebsiteConfig(name: "defaults"),
            WebsiteConfig(name: "whole", url: "https://example.org"),
            WebsiteConfig(name: "not valid!", url: "http://example.org/\"quoted\"", rate: -3, schedule: "sometimes", robots: "ignore"),
        ], "sections parsed in order, mistyped ones kept")
        try expectEqual(config.retention.hourly, 12, "a later section is still read")
        let text = try saved(config)
        let again = try load(text)
        try expectEqual(again.websites, config.websites, "same sites after a save")
        try expectEqual(try saved(again), text, "same bytes after a second save")
        let checked = config.websiteSites()
        try expectEqual(checked.sites.map(\.name), ["whole"], "only valid sites are usable")
        try expectEqual(checked.problems.count, 3, "every other one says why")
    }

    func test_configWithoutSitesIsUnchanged() throws {
        let config = try load("[source]\npaths = [\"~/data\"]\n[retention]\nhourly = 1.5\n[website]\nurl = \"https://example.com\"\n")
        try expect(config.websites.isEmpty, "no site without a named section")
        try expectEqual(config.retention.hourly, 24, "a decimal elsewhere is still ignored")
        try expect(!(try saved(config)).contains("website"), "nothing is added to an older file")
    }

    func test_siteValidation() throws {
        func problem(_ config: WebsiteConfig) -> WebsiteSiteError? {
            do { _ = try config.site(); return nil } catch { return error as? WebsiteSiteError }
        }
        for name in ["", "..", "a/b", ".hidden", "-x", "caffè", "a b", "a.b", String(repeating: "a", count: 65)] {
            try expectEqual(problem(WebsiteConfig(name: name, url: siteURL)), .invalidName(name), "name «\(name)»")
        }
        for url in ["", "example.com", "ftp://example.com", "https://user:secret@example.com", "https:///x",
                    "https://example.com/?a=1", "https://example.com/#x"] {
            try expectEqual(problem(WebsiteConfig(name: "a", url: url)), .invalidURL(url), "url «\(url)»")
        }
        try expectEqual(problem(WebsiteConfig(name: "a", url: "http://example.com")), .notHTTPS("http://example.com"), "https only")
        for rate in [0, -1, 2.5] {
            try expectEqual(problem(WebsiteConfig(name: "a", url: siteURL, rate: rate)), .invalidRate(rate), "rate \(rate)")
        }
        try expectEqual(problem(WebsiteConfig(name: "a", url: siteURL, schedule: "x")), .invalidSchedule("x"), "schedule")
        try expectEqual(problem(WebsiteConfig(name: "a", url: siteURL, robots: "ignore")), .invalidRobots("ignore"), "a mistyped rule is never a permission")
        try expectEqual(try WebsiteConfig(name: "a", url: siteURL).site().robots, .respect, "robots.txt is respected by default")

        let site = try WebsiteConfig(name: "a", url: "https://WWW.Example.com").site()
        try expectEqual(site.url.absoluteString, "https://www.example.com/", "the address to request keeps www")
        try expectEqual(site.siteID, try WebsiteConfig(name: "renamed", url: "https://example.com/").site().siteID,
                        "same archive after a rename")
        var config = try load("")
        config.websites = [WebsiteConfig(name: "a", url: siteURL), WebsiteConfig(name: "b", url: "https://example.com")]
        try expectEqual(config.websiteSites().problems, [.duplicate("b", "a")], "two names never share an archive")
    }

    // MARK: - Names

    func test_pageIDsAreStableAndDistinct() throws {
        func id(_ text: String) throws -> String {
            guard let url = WebsiteURL(text) else { throw TestFailure.failed("not a URL: \(text)") }
            return url.id
        }
        // Fixed on purpose: a different value would orphan every archive already on disk.
        try expectEqual(try id("https://example.com/"), "0f115db062b7c0dd030b16878c99dea5", "id formula")
        let same = [
            ["https://example.com", "https://example.com/", "http://www.example.com:80/", "HTTPS://Example.COM.:443/#top", " https://example.com/? "],
            ["https://example.com/caff\u{E8} x", "https://example.com/caff%C3%A8%20x", "https://example.com/caff%c3%a8 x/"],
            ["https://example.com/~a/b", "https://example.com/%7Ea/x/../b", "https://example.com/%7ea/./b"],
        ]
        for group in same {
            try expectEqual(Set(try group.map(id)).count, 1, "same page: \(group)")
        }
        let distinct = ["https://example.com/", "https://example.com/About", "https://example.com/about",
                        "https://example.com/\u{E9}", "https://example.com/e\u{301}", "https://example.com/e",
                        "https://example.com/a/b", "https://example.com/a%2Fb", "https://example.com/a%252Fb",
                        "https://example.com/a?p=1", "https://example.com/a?p=2", "https://example.com:8443/",
                        "https://sub.example.com/", "https://example.org/", "https://example.com/\u{65E5}\u{672C}"]
        try expectEqual(Set(try distinct.map(id)).count, distinct.count, "different pages never share a folder")
        try expect(try distinct.allSatisfy { WebsiteLayout.isHex(try id($0), 32) }, "ids differ by more than case")
    }

    func test_pathsOutsideTheLayoutAreRejected() throws {
        let id = WebsiteURL(siteURL)!.id, sha = WebsiteHash.hex(Data())
        let bad = ["", "/", "..", "../x", "/etc/hosts", "index.json/", "./index.json", "pages/../index.json", "pages/\(id)/../../x",
                   "pages/\(id)/other.html", "pages/\(id.uppercased())/page.json", "pages/downloads/page.json", "pages//page.json",
                   "assets/00/\(sha).png", "assets/\(sha.prefix(2))/\(sha).db", "assets/\(sha.prefix(2))/\(sha).png.bak",
                   "removed/2027-1-01/pages/\(id)/page.json", "site/sitemap/../x.xml.txt", "site/other.json", ".progress.json"]
        try withArchive { archive in
            let staging = try WebsiteStaging(archive: archive, siteURL: siteURL)
            for path in bad {
                try expectError(.invalidPath(path)) { try staging.write(Data("x".utf8), to: path) }
                try expectError(.invalidPath(path)) { _ = try staging.read(path) }
                try expectError(.invalidPath(path)) { _ = try staging.carry(path) }
            }
            try expectError(.invalidPath("manifest.json")) { try staging.write(Data(), to: "manifest.json") }
            try expectEqual(try WebsiteTree.paths(in: archive.folder).sorted(), [".lock", "staging/.progress.json"], "nothing was written")

            let hostile = try staging.storeAsset(Data("x".utf8), url: "https://example.com/../../x.sqlite", contentType: "", ext: "../sqlite", use: nil)
            try expectEqual(hostile.ext, "bin", "an unknown extension is never used")
            try addPage(1, to: staging)
            try FileManager.default.createSymbolicLink(atPath: archive.staging.path + "/site", withDestinationPath: "/etc")
            try expectError(.unexpectedFile("site")) { _ = try staging.finish(adapter: "generic", toolVersion: "test", gate: openGate) }
            try expect(!FileManager.default.fileExists(atPath: archive.current.path), "a tree with a link is never published")
        }
        for id in ["..", "", "a/b", sha] {
            try expectError(.invalidSiteID(id)) { _ = try WebsiteArchive(siteID: id, root: FileManager.default.temporaryDirectory) }
        }
    }

    // MARK: - Unchanged content

    func test_volatileValuesAreIgnoredAndRealChangesAreNot() throws {
        let page = "pages/x/raw.html.txt"
        func html(_ token: String, _ body: String) -> Data {
            Data("<meta content=\"k\" name=\"a\"><meta name=\"csrf-token\" content=\"\(token)\"><script nonce='\(token)'>{\"crumb\": \"\(token)\"}</script>\(body)".utf8)
        }
        let standard = WebsiteFingerprint.standard
        try expectEqual(standard.value(html("a1", "x"), path: page), standard.value(html("longer-b2", "x"), path: page), "tokens are ignored")
        try expect(standard.value(html("a", "x"), path: page) != standard.value(html("a", "y"), path: page), "a real change is seen")
        try expect(standard.value(html("a", "x"), path: "index.json") != standard.value(html("b", "x"), path: "index.json"), "only raw answers are masked")
        try expect(standard.value(Data([0xFF, 0x41]), path: page) != standard.value(Data([0xFE, 0x41]), path: page), "broken UTF-8 is compared too")

        let custom = try WebsiteFingerprint(adding: [#"rendered at (\d+)"#])
        try expectEqual(custom.value(Data("rendered at 1".utf8), path: page), custom.value(Data("rendered at 22".utf8), path: page), "adapter rule")
        try expect(standard.value(Data("rendered at 1".utf8), path: page) != standard.value(Data("rendered at 22".utf8), path: page), "off by default")
        try expectError(.invalidPattern("abc")) { _ = try WebsiteFingerprint(adding: ["abc"]) }
    }

    func test_duplicateAssetsAreStoredOnce() throws {
        try withArchive { archive in
            let staging = try WebsiteStaging(archive: archive, siteURL: siteURL)
            try addPage(1, to: staging)
            let id = WebsiteURL(url(1))!.id
            let first = try staging.storeAsset(Data("same".utf8), url: "https://example.com/b.jpg", contentType: "image/jpeg", ext: "jpg", use: .init(page: id, block: "2"))
            let second = try staging.storeAsset(Data("same".utf8), url: "https://example.com/a.JPEG", contentType: "image/jpeg", ext: "JPEG", use: .init(page: id, block: "1"))
            try expectEqual(first.path, second.path, "one file for the same content")
            try expectEqual(second.urls, ["https://example.com/a.JPEG", "https://example.com/b.jpg"], "both addresses kept, sorted")
            try expectEqual(second.uses.map(\.block), ["1", "2"], "both uses kept, sorted")
            try expectSwapped(try staging.finish(adapter: "generic", toolVersion: "test", gate: openGate))
            try expectEqual(try WebsiteTree.paths(in: archive.current.appendingPathComponent("assets")).count, 2, "two contents, two files")
            try expect(try WebsiteTree.paths(in: archive.partial).isEmpty, "no download left behind")
        }
    }

    func test_identicalCrawlRewritesOnlyTheManifest() throws {
        try withArchive { archive in
            try expectSwapped(try crawl(archive, pages: 0..<5, nonce: "first"))
            var before = try identities(archive.current)
            usleep(20_000)
            try expectSwapped(try crawl(archive, pages: 0..<5, nonce: "second", day: 7))
            var after = try identities(archive.current)
            try expect(before.removeValue(forKey: "manifest.json") != after.removeValue(forKey: "manifest.json"), "the manifest is new")
            try expectEqual(after, before, "same files, same dates")
            try expectEqual(after.count, 5 * 3 + 2, "every file was compared")
            try expect(try archive.currentManifest()!.problems(in: archive.current).isEmpty, "manifest matches the files")

            let kept = try Data(contentsOf: archive.current.appendingPathComponent(WebsiteLayout.page(WebsiteURL(url(0))!.id, WebsiteLayout.rawHTML)))
            try expectSwapped(try crawl(archive, pages: 0..<5, text: "TEXT", day: 14))
            let old = archive.previous.appendingPathComponent(WebsiteLayout.page(WebsiteURL(url(0))!.id, WebsiteLayout.rawHTML))
            try expectEqual(try Data(contentsOf: old), kept, "a changed page never writes through the shared file")
            let changed = try identities(archive.current).filter { after[$0.key] != $0.value }.map(\.key)
            try expectEqual(changed.filter { $0 != "manifest.json" }.count, 5, "only the five changed pages are new: \(changed)")
        }
    }

    // MARK: - Staging and exchange

    func test_interruptedCrawlResumes() throws {
        try withArchive { archive in
            var staging: WebsiteStaging? = try WebsiteStaging(archive: archive, siteURL: siteURL)
            try addPage(1, to: staging!)
            staging!.progress.queue = [url(2)]
            staging!.progress.done = [url(1)]
            staging!.progress.consecutive429 = 3
            staging!.progress.retryAt = Date(timeIntervalSince1970: 1_800_000_000)
            try staging!.saveProgress()
            // Stored after the last save: the interrupted run no longer knows it.
            try staging!.storeAsset(Data("orphan".utf8), url: "https://example.com/o.png", contentType: "image/png", ext: "png", use: nil)
            let progress = staging!.progress
            try expectError(.inUse) { _ = try WebsiteStaging(archive: archive, siteURL: siteURL) }
            staging = nil

            let resumed = try WebsiteStaging(archive: archive, siteURL: siteURL)
            try expectEqual(resumed.progress.generation, progress.generation, "same crawl")
            try expectEqual(resumed.progress.queue, [url(2)], "queue restored")
            try expectEqual(resumed.progress.done, [url(1)], "done set restored")
            try expectEqual(resumed.progress.consecutive429, 3, "429 count restored")
            try expectEqual(resumed.progress.retryAt, progress.retryAt, "waiting time restored")
            try addPage(2, to: resumed)
            resumed.progress.queue = []
            try expectSwapped(try resumed.finish(adapter: "generic", toolVersion: "test", gate: openGate))
            let manifest = archive.currentManifest()!
            try expectEqual(manifest.pages, 2, "both pages")
            try expectEqual(manifest.assets, 2, "the unknown file is dropped")
            try expect(try manifest.problems(in: archive.current).isEmpty, "consistent archive")
            try expect(!FileManager.default.fileExists(atPath: archive.current.path + "/.progress.json"), "no progress file is published")
            try expectError(.finished) { try resumed.saveProgress() }
        }
    }

    func test_failuresLeaveCurrentUntouched() throws {
        try withArchive { archive in
            try expectSwapped(try crawl(archive, pages: 0..<3))
            let before = try identities(archive.current)

            var failing = openGate
            failing.rename = { _, _, _ in errno = EIO; return -1 }
            try expectError(.system("renamex_np", EIO)) { try crawl(archive, pages: 0..<3, text: "new", gate: failing) }
            try expectEqual(try identities(archive.current), before, "a failed exchange changes nothing")

            let staging = try WebsiteStaging(archive: archive, siteURL: siteURL)
            try expect(staging.progress.readyToSwap, "the crawl is kept")
            let raw = WebsiteLayout.page(WebsiteURL(url(1))!.id, WebsiteLayout.rawHTML)
            try FileManager.default.removeItem(at: archive.staging.appendingPathComponent(raw))
            try expectError(.missingFile(raw)) { _ = try staging.finish(adapter: "generic", toolVersion: "test", gate: openGate) }
            try expectEqual(try identities(archive.current), before, "an incomplete crawl changes nothing")

            try staging.write(Data("again".utf8), to: raw)
            // A reader during the exchange must always find a whole copy.
            let stop = ResultBox<Bool>(), misses = ResultBox<Int>(), done = DispatchSemaphore(value: 0), started = DispatchSemaphore(value: 0)
            let lock = NSLock()
            misses.value = 0
            let manifest = archive.current.appendingPathComponent("manifest.json").path
            Thread.detachNewThread {
                started.signal()
                while lock.withLock({ stop.value != true }) { if access(manifest, F_OK) != 0 { misses.value! += 1 } }
                done.signal()
            }
            started.wait()
            let outcome = Result { try staging.finish(adapter: "generic", toolVersion: "test", gate: openGate) }
            lock.withLock { stop.value = true }
            done.wait()
            try expectSwapped(try outcome.get())
            try expectEqual(misses.value, 0, "current/ never disappears")
            try expectEqual(try identities(archive.previous), before, "the old copy is kept as previous")
        }
    }

    func test_pageDropIsRefusedUntilAccepted() throws {
        try withArchive { archive in
            try expectSwapped(try crawl(archive, pages: 0..<40))
            let before = try identities(archive.current)
            try expectEqual(try crawl(archive, pages: 0..<37), .refusedDrop(previous: 40, found: 37), "7.5% fewer is refused")
            try expectEqual(try identities(archive.current), before, "current is kept")
            try expect(FileManager.default.fileExists(atPath: archive.staging.path + "/index.json") == false
                       && FileManager.default.fileExists(atPath: archive.staging.path + "/pages"), "staging is kept for inspection")

            let accepted = try WebsiteStaging(archive: archive, siteURL: siteURL, acceptingRefused: true)
            try expectEqual(accepted.progress.pages.count, 37, "accepting continues the refused crawl")
            try expectSwapped(try accepted.finish(adapter: "generic", toolVersion: "test", acceptDrop: true, gate: openGate))
            try expectEqual(archive.currentManifest()?.removedPages, 3, "missing pages are kept as removed")

            try expectEqual(try crawl(archive, pages: 0..<10), .refusedDrop(previous: 37, found: 10), "refused again")
            let next = try WebsiteStaging(archive: archive, siteURL: siteURL)
            try expect(next.progress.pages.isEmpty, "the next ordinary crawl starts over")
        }
        try withArchive { archive in
            try expectSwapped(try crawl(archive, pages: 0..<40))
            try expectSwapped(try crawl(archive, pages: 0..<38))
        }
    }

    func test_swapWaitsForTheMacBackup() throws {
        try withArchive { archive in
            var waits: [TimeInterval] = []
            var gate = WebsiteSwapGate(backupIsRunning: { true }, wait: { waits.append($0) })
            try expectEqual(try crawl(archive, pages: 0..<2, gate: gate), .postponed, "a backup that never ends postpones")
            try expectEqual(waits, Array(repeating: 60, count: 360), "every minute for six hours")
            try expect(!FileManager.default.fileExists(atPath: archive.current.path), "nothing was published")

            waits = []
            gate.backupIsRunning = { waits.count < 3 }
            let staging = try WebsiteStaging(archive: archive, siteURL: siteURL)
            try expect(staging.progress.readyToSwap, "the finished crawl is waiting")
            try expectSwapped(try staging.finish(adapter: "generic", toolVersion: "test", gate: gate))
            try expectEqual(waits.count, 3, "published as soon as the backup ended")
        }
    }

    func test_macBackupDetection() throws {
        let safety = SafetyTests()
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let writer = StatusWriter(directory: box.state)
        func running(_ destination: String?) -> Bool { WebsiteSwapGate.macBackupIsRunning(status: writer, destination: destination) }
        try expect(!running(box.dest), "never backed up")
        let marker = box.dest + "/rustymacbackup.lock"
        let session = try BackupEngine.acquireLock(at: marker)
        try expect(running(box.dest), "a live marker is enough, whatever the status says")
        BackupEngine.releaseLock(at: marker, session: session)
        try writer.write(status: BackupStatusFile(state: "running"))
        try expect(!running(box.dest), "a crashed backup does not hold the copy for ever")
        try expect(running(box.dest + "/absent"), "a destination out of reach: wait")
        try expect(running(nil), "no known destination: wait")
        try writer.write(status: BackupStatusFile(state: "idle"))
        try expect(!running(box.dest + "/absent"), "idle")
    }

    func test_crashAroundTheExchangeIsRepaired() throws {
        try withArchive { archive in
            try expectSwapped(try crawl(archive, pages: 0..<2))
            let old = try identities(archive.current)
            // Stopped right after the exchange: new tree with its progress file, old tree in staging.
            var crashing = openGate
            crashing.rename = { from, to, flags in _ = renamex_np(from, to, flags); errno = EINTR; return -1 }
            try expectError(.system("renamex_np", EINTR)) { try crawl(archive, pages: 0..<3, gate: crashing) }
            let generation = archive.currentManifest()?.generation

            let next = try WebsiteStaging(archive: archive, siteURL: siteURL)
            try expect(next.progress.pages.isEmpty && next.progress.generation != generation, "a new crawl begins")
            try expectEqual(archive.currentManifest()?.pages, 3, "the published copy stays")
            try expect(!FileManager.default.fileExists(atPath: archive.current.path + "/.progress.json"), "its progress file is gone")
            try expectEqual(try identities(archive.previous), old, "the old tree became previous")
        }
    }

    // MARK: - Pages that disappear

    func test_removedPagesAreKeptWithDateAndImages() throws {
        try withArchive { archive in
            try expectSwapped(try crawl(archive, pages: 0..<4))
            let id = WebsiteURL(url(3))!.id
            let raw = try Data(contentsOf: archive.current.appendingPathComponent(WebsiteLayout.page(id, WebsiteLayout.rawHTML)))
            func page(_ id: String) -> WebsitePage? {
                WebsiteJSON.read(WebsiteIndex.self, archive.current.appendingPathComponent("index.json"))?.pages.first { $0.id == id }
            }
            let day = WebsiteStaging.day(Date(timeIntervalSince1970: 1_800_000_000 + 7 * 86_400))
            let kept = archive.current.appendingPathComponent(WebsiteLayout.removedPage(id, on: day, WebsiteLayout.rawHTML))
            // Later crawls neither move it again nor lose it.
            for crawlDay in [7.0, 14, 21] {
                try expectSwapped(try crawl(archive, pages: 0..<3, day: crawlDay, acceptDrop: true))
                try expectEqual(try Data(contentsOf: kept), raw, "page kept under the day it disappeared")
                try expectEqual(page(id)?.status, .removed, "index says removed")
                try expectEqual(page(id)?.removedOn, day, "index says when")
                try expect(!FileManager.default.fileExists(atPath: archive.current.path + "/pages/\(id)"), "no longer among the live pages")
                try expectEqual(archive.currentManifest()?.assets, 4, "its image is kept too")
                try expectEqual(try WebsiteTree.paths(in: archive.current.appendingPathComponent("removed")).count, 2, "one dated copy")
                try expect(try archive.currentManifest()!.problems(in: archive.current).isEmpty, "consistent archive")
            }
            try expectSwapped(try crawl(archive, pages: 0..<4, day: 28))
            try expectEqual(page(id)?.status, .ok, "back on the site")
            try expect(FileManager.default.fileExists(atPath: kept.path), "the dated copy stays")
        }
    }

    func test_pagesNotReachedAreCarriedOver() throws {
        try withArchive { archive in
            try expectSwapped(try crawl(archive, pages: 0..<4))
            let before = try identities(archive.current)
            let staging = try WebsiteStaging(archive: archive, siteURL: siteURL)
            try addPage(0, to: staging)
            try addPage(1, to: staging)
            staging.progress.failures = [.init(url: url(2), reason: "timeout")]
            staging.progress.queue = [url(3), url(9)]
            try expectSwapped(try staging.finish(adapter: "generic", toolVersion: "test", gate: openGate))
            try expectEqual(archive.currentManifest()?.pages, 4, "an error is not a removal")
            var after = try identities(archive.current)
            after["manifest.json"] = before["manifest.json"]
            try expectEqual(after, before, "every file is the one of the last copy")
        }
    }

    func test_damagedFilesAreReportedAndNotCarried() throws {
        try withArchive { archive in
            try expectSwapped(try crawl(archive, pages: 0..<2))
            let asset = WebsiteLayout.asset(WebsiteHash.hex(Data("image 0".utf8)), "png")
            try Data("IMAGE 0".utf8).write(to: archive.current.appendingPathComponent(asset))
            try expectEqual(try archive.currentManifest()!.problems(in: archive.current), [asset], "same size, different content")
            let staging = try WebsiteStaging(archive: archive, siteURL: siteURL)
            try expect(!(try staging.carry(asset)), "a damaged file must be fetched again")
            try addPage(0, to: staging)
            try addPage(1, to: staging)
            try expectSwapped(try staging.finish(adapter: "generic", toolVersion: "test", gate: openGate))
            try expect(try archive.currentManifest()!.problems(in: archive.current).isEmpty, "repaired by the next crawl")
        }
    }

    // MARK: - The Mac backup

    /// One file for every name the layout allows.
    private func fullArchive(_ archive: WebsiteArchive) throws {
        try expectSwapped(try crawl(archive, pages: 0..<3))
        let staging = try WebsiteStaging(archive: archive, siteURL: siteURL)
        let page = WebsitePage(url: "https://www.example.com/downloads/models.db")!
        for file in WebsiteLayout.pageFiles { try staging.write(Data(file.utf8), to: WebsiteLayout.page(page.id, file)) }
        try staging.record(page)
        for ext in WebsiteLayout.assetExtensions.sorted() {
            try staging.storeAsset(Data("asset \(ext)".utf8), url: "https://example.com/logs/x.\(ext)", contentType: "", ext: ext, use: .init(page: page.id))
        }
        for file in WebsiteLayout.siteFiles { try staging.write(Data("{}".utf8), to: "site/" + file) }
        try staging.write(Data("a".utf8), to: WebsiteLayout.sitemap(WebsiteURL("https://example.com/sitemap.xml")!))
        try staging.write(Data("b".utf8), to: WebsiteLayout.style(WebsiteURL("https://example.com/site.css")!))
        for index in 0..<2 { try addPage(index, to: staging) }
        try expectSwapped(try staging.finish(adapter: "generic", toolVersion: "test", acceptDrop: true, gate: openGate))
    }

    func test_noArchivePathIsExcluded() throws {
        try withArchive { archive in
            try fullArchive(archive)
            let filter = ExcludeFilter(patterns: defaultExcludePatterns)
            let base = "Library/Application Support/MacBackup4Dev/Websites/\(archive.siteID)/current"
            try expect(WebsiteArchive.defaultRoot.path.hasSuffix("/Library/Application Support/MacBackup4Dev/Websites"), "tested where it really is")
            let paths = try FileManager.default.subpathsOfDirectory(atPath: archive.current.path)
            try expect(paths.contains { $0.hasPrefix("removed/") && $0.hasSuffix(".txt") }, "removed pages are covered")
            for ext in WebsiteLayout.assetExtensions { try expect(paths.contains { $0.hasSuffix("." + ext) }, "\(ext) is covered") }
            for path in paths {
                try expect(!filter.isExcluded(relativePath: base + "/" + path), "excluded from the backup: \(path)")
                try expect(!filter.shouldSkipDirectory(relativePath: base + "/" + path), "folder skipped by the backup: \(path)")
            }
        }
    }

    func test_macBackupHardLinksUnchangedFiles() throws {
        let safety = SafetyTests()
        let box = try safety.makeSandbox(); defer { safety.cleanup(box) }
        let websites = "Library/Application Support/MacBackup4Dev/Websites"
        let archive = try WebsiteArchive(siteID: WebsiteURL(siteURL)!.id, root: URL(fileURLWithPath: box.home + "/" + websites))
        try fullArchive(archive)
        let source = "\(websites)/\(archive.siteID)/current"
        let config = safety.config(box, sources: [source])
        let first = try safety.runEngine(config, box)
        try expect(first.manifest.complete, "complete: \(first.manifest.incompleteReasons)")

        // A second crawl of the same site: the pages of the archive, one of them changed.
        let staging = try WebsiteStaging(archive: archive, siteURL: siteURL)
        for page in WebsiteJSON.read(WebsiteIndex.self, archive.current.appendingPathComponent("index.json"))!.pages where page.status == .ok {
            try expect(try staging.carryPage(page.id), "carried \(page.url)")
        }
        for path in try WebsiteTree.paths(in: archive.current) where path.hasPrefix("site/") { try expect(try staging.carry(path), path) }
        let changed = WebsiteLayout.page(WebsiteURL(url(0))!.id, WebsiteLayout.rawHTML)
        try staging.write(Data("changed".utf8), to: changed)
        try expectSwapped(try staging.finish(adapter: "generic", toolVersion: "test", gate: openGate))
        let second = try safety.runEngine(config, box)
        try expect(second.manifest.complete, "complete: \(second.manifest.incompleteReasons)")

        let before = try identities(first.snapshot.appendingPathComponent(source))
        let after = try identities(second.snapshot.appendingPathComponent(source))
        try expectEqual(Set(after.keys), Set(try WebsiteTree.paths(in: archive.current)), "every file of the archive is in the snapshot")
        let copied = after.filter { before[$0.key]?.inode != $0.value.inode }.keys.sorted()
        try expectEqual(copied, ["manifest.json", changed].sorted(), "everything else is the same file on the backup disk")
        try expect(try WebsiteManifest.read(from: second.snapshot.appendingPathComponent(source))!
            .problems(in: second.snapshot.appendingPathComponent(source)).isEmpty, "the saved copy matches its manifest")
    }
}
