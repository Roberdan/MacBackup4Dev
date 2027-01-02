import Darwin
import Foundation

/// Invented panel kits. The secrets are put together here: written whole they would look real to a scanner.
final class WebsitePanelTests {
    private static let url = "https://example.com"
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)   // 15 January 2027
    private let manifest = #"{"date": "2027-01-10", "by": "Example", "sections": {"site-settings": "captured", "design": "captured", "code-injection": "captured", "pages": "captured", "forms": "captured", "redirects": "captured", "domains": "captured", "integrations": "captured", "exports": "captured"}}"#

    private static let mixed = "aB3dE5fG7hJ9kL2mN4pQ6rS8tU0vW1xY3zA5bC7dE9fG"
    private static let hex = "0123456789abcdef0123456789abcdef"

    /// Everything a kit needs, in a temporary home.
    private final class Desk {
        let box: SafetyTests.Sandbox
        let kit: URL
        let config: URL
        let archive: WebsiteArchive
        var isBackupRunning = false
        var limits = WebsitePanelKit.Limits()
        var now = WebsitePanelTests.now

        init() throws {
            box = try SafetyTests().makeSandbox()
            kit = box.root.appendingPathComponent("kit")
            config = box.root.appendingPathComponent("config.toml")
            archive = try WebsiteArchive(siteID: WebsiteURL(WebsitePanelTests.url)!.id, root: WebsiteArchive.root(home: box.home))
            var settings = SafetyTests().config(box, sources: ["data"])
            settings.websites = [.init(name: "demo", url: WebsitePanelTests.url)]
            try settings.save(to: config)
            try FileManager.default.createDirectory(at: kit, withIntermediateDirectories: true)
        }

        func put(_ name: String, _ text: String) throws { try SafetyTests().write(text, to: kit.path + "/" + name) }
        func put(_ name: String, _ data: Data) throws {
            try put(name, "")
            try data.write(to: kit.appendingPathComponent(name))
        }
        func link(_ name: String, to target: String) throws {
            try FileManager.default.createSymbolicLink(atPath: kit.path + "/" + name, withDestinationPath: target)
        }
        func reset() throws {
            try FileManager.default.removeItem(at: kit)
            try FileManager.default.createDirectory(at: kit, withIntermediateDirectories: true)
        }

        @discardableResult
        func load(rename: WebsiteSwapGate.Rename = { renamex_np($0, $1, $2) }) throws -> WebsitePanel {
            try WebsitePanelKit.importKit(at: kit, into: archive, isEncrypted: true, confirmed: false, limits: limits, now: now,
                                          backupIsRunning: { self.isBackupRunning }, rename: rename)
        }

        func run(_ arguments: String...) -> (text: String, isDone: Bool) {
            var lines: [String] = []
            var command = WebsiteCommand(config: config, home: box.home, destination: { throw TestFailure.failed("no disk") })
            command.environment.gate = WebsiteSwapGate(backupIsRunning: { self.isBackupRunning }, wait: { _ in })
            command.say = { lines.append($0) }
            command.notify = { _, _ in }
            do { try command.run(arguments) } catch { return ((lines + [error.localizedDescription]).joined(separator: "\n"), false) }
            return (lines.joined(separator: "\n"), true)
        }

        var panelFolder: URL { archive.current.appendingPathComponent("panel") }
        /// Every byte stored for the site, lists included.
        func stored() throws -> String {
            try WebsiteTree.paths(in: archive.folder).map { try String(decoding: Data(contentsOf: archive.folder.appendingPathComponent($0)), as: UTF8.self) }
                .joined(separator: "\n")
        }
        func text(_ original: String) throws -> String {
            guard let file = WebsitePanel.read(in: archive.current)?.kit.first(where: { $0.original == original }) else {
                throw TestFailure.failed("not imported: \(original)")
            }
            return try String(contentsOf: archive.current.appendingPathComponent(file.path), encoding: .utf8)
        }
    }

    private func withDesk(_ body: (Desk) throws -> Void) throws {
        let desk = try Desk()
        defer { SafetyTests().cleanup(desk.box) }
        try body(desk)
    }

    private func fill(_ desk: Desk) throws {
        try desk.put("manifest.json", manifest)
        try desk.put("site-settings.json", #"{"language": "it", "timeZone": "Europe/Rome", "seo": {"title": "Example"}}"#)
        try desk.put("design/custom.css", "body { color: #123456 }")
        try desk.put("design/shots/home.png", Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]))
        try desk.put("code-injection/header.html", "<script>window.demo = 1</script>")
        try desk.put("pages/downloads.json", #"{"slug": "downloads", "draft": true}"#)
        try desk.put("forms.json", #"{"forms": [{"name": "Contact", "page": "/contact", "fields": [{"label": "Email", "type": "email", "required": true, "placeholder": "you@example.com"}], "storage": {"type": "sheet", "name": "Contacts"}, "notificationEmail": "office@example.com"}]}"#)
        try desk.put("redirects.txt", "/old -> /new 301\n/a -> /b 302\n")
        try desk.put("domains.json", #"{"domain": "example.com", "records": [{"type": "MX", "value": "mail.example.com"}, {"type": "TXT", "value": "v=spf1 -all"}]}"#)
        try desk.put("integrations.json", #"[{"name": "Newsletter service"}, {"name": "Analytics"}]"#)
        try desk.put("exports/site.xml", "<rss><channel><title>Example</title><item><title>One</title></item></channel></rss>")
    }

    private func expectError(_ expected: WebsitePanelKitError, _ body: () throws -> Void) throws {
        do { try body() } catch let error as WebsitePanelKitError { return try expectEqual(error, expected, "wrong error") }
        try fail("expected \(expected)")
    }

    private func expectText(_ text: String, _ parts: String...) throws {
        for part in parts { try expect(text.contains(part), "«\(part)» is missing from:\n\(text)") }
    }

    private func section(_ panel: WebsitePanel, _ section: WebsitePanelSection) -> WebsitePanel.Section { panel.sections.first { $0.section == section }! }

    // MARK: - Secrets

    /// Kind, text around it, secret.
    private static let secrets: [(WebsiteSecrets.Kind, String, String)] = [
        (.privateKey, "-----BEGIN RSA PRIVATE" + " KEY-----\n§\n-----END RSA PRIVATE" + " KEY-----", "MIIBOgIB" + "AAJBAKj34GkxFhD9"), // synthetic test value
        (.privateKey, "-----BEGIN PRIVATE" + " KEY-----\n§\n", "MIIBOgIBAAJBAKj34GkxFhD8"),
        (.bearer, "curl -H 'Authorization: Bearer §'", "abcdefabcdef"),
        (.bearer, "use bearer § here", "a1b2c3d4e5"),
        (.basicAuth, "{\"headers\": {\"Authorization\": \"Basic §\"}}", Data("user:pass-1".utf8).base64EncodedString()),
        (.basicAuth, "send Basic § to it", Data("someone:else2".utf8).base64EncodedString()),
        (.urlPassword, "ftp://user:§@example.com/", "s3cret-ftp"),
        (.webhook, "https://hooks.slack" + ".com/services/§", "T000/B000/XXyyZZ11"),
        (.webhook, "<a href=\"https://discord" + ".com/api/webhooks/§\">", "123456/abcDEF-99"),
        (.webhook, "https://example.org/hooks/§", "aB3dE5fG7hJ9kL2mN4pQ"),
        (.providerKey, "id §", "AKIA" + "ABCDEFGHIJKLMNOP"),
        (.providerKey, "§", "gh" + "p_" + String(mixed.prefix(36))),
        (.providerKey, "pay('§')", "sk_" + "live_" + String(mixed.prefix(24))),
        (.providerKey, "§;", "xox" + "b-1234567890-abcdef"),
        (.providerKey, "maps.example.com/js?v=3&x=§", "AI" + "za" + String(mixed.prefix(35))),
        (.providerKey, "§", "S" + "G." + String(mixed.prefix(20)) + "." + String(mixed.prefix(30))),
        (.providerKey, "§", hex + "-us12"),
        (.providerKey, "§", "sk" + "-proj-" + String(mixed.prefix(30))),
        (.providerKey, "bot §", "123456789:" + String(mixed.prefix(35))),
        (.token, "§", "ey" + "JhbGciOiJIUzI1NiJ9.ey" + "JzdWIiOiIxMjM0In0.c2lnbmF0dXJl"),
        (.token, "Endpoint=x;AccountKey=§;", "abcd1234efgh=="),
        (.password, "smtp_password = \"§\"", "due parole"),
        (.password, "var c = '{\"dbPassword\":\"§\"}'", "hunter2x"),
        (.password, "data-c=\"{&quot;password&quot;:&quot;§&quot;}\"", "hunter2y"),
        (.password, "let s = \"{\\\"password\\\":\\\"§\\\"}\"", "hunter2z"),
        (.password, "password: '§'", "it\\'s-1-secret"),
        (.password, "s:8:\"password\";s:9:\"§\";", "hunter2-w"),
        (.password, "<wp:post_password><![CDATA[§]]></wp:post_password>", "open]sesame1"),
        (.password, "<input name=\"password\" type=\"hidden\" value=\"§\">", "hunter2v"),
        (.password, "<input value='§' name='password'>", "hunter2u"),
        (.token, "xhr.setRequestHeader(\"X-Api-Key\", \"§\")", "abc-def-123"),
        (.token, "https://example.com/x?a=1&amp;access_token=§&amp;b=2", "tok123456"),
        (.token, "<wp:meta_key>_api_key</wp:meta_key>\n<wp:meta_value><![CDATA[§]]></wp:meta_value>", "meta-789-x"),
        (.random, "{\"mapKey\": \"§\"}", "q8Zt3LmP0xWv7RbN2cYd"),
        (.random, "licenseKey=§", "Q8ZT3-LMP0X-WV7RB-N2CYD"),
        (.personal, "<wp:comment_author_email><![CDATA[§]]></wp:comment_author_email>", "visitor@example.org"),
    ]

    func test_everyKindOfSecretIsFound() throws {
        for (kind, around, secret) in Self.secrets {
            var finder = WebsiteSecrets()
            let text = "first line\n" + around.replacingOccurrences(of: "§", with: secret) + "\nlast line"
            let (clean, findings) = finder.redact(text, isProse: false)
            try expect(!clean.contains(secret), "\(kind) left in: \(around)")
            try expectEqual(findings.map(\.kind), [kind], "kind of: \(around)")
            try expect(findings[0].field.hasPrefix("riga "), "where: \(findings[0].field)")
            try expect(clean.hasPrefix("first line\n") && clean.hasSuffix("last line") && clean.contains(kind.marker), "the rest stays: \(clean)")
            let again = finder.redact(clean, isProse: false)
            try expect(again.findings.isEmpty && again.text == clean, "a cleaned text is clean: \(again.text)")
        }
        try expectEqual(Set(Self.secrets.map(\.0)), Set(WebsiteSecrets.Kind.allCases), "every kind is tried")

        for (note, secret) in [("**Password:** due parole", "due parole"), ("API key: abc123def (test)", "abc123def"), ("| Password | hunter2 |", "hunter2"),
                               ("la password è hunter22", "hunter22"), ("Token di accesso = abcd-1234", "abcd-1234")] {
            var finder = WebsiteSecrets()
            let clean = finder.redact(note, isProse: true).text
            try expect(!clean.contains(secret) && clean.contains("[REDACTED"), "note: \(clean)")
        }

        // In JSON the values are read, not the text: escaped letters and separated names hide nothing.
        let json = WebsiteJSONValue(Data(#"{"a": {"p\u0061ssword": "\u0068unter2", "pin": 7}, "list": [{"name": "API_KEY", "value": "abc-123-x"}], "smtp_password": 12345678, "passwordProtected": true, "secrets": ["one-two-3"], "header": "<script>var apiKey = 'zz-11-yy'</script>"}"#.utf8))!
        var finder = WebsiteSecrets()
        let (clean, findings) = finder.redact(json)
        try expectEqual(findings.map(\.field).sorted(), ["a.password", "header, riga 1 (apiKey)", "list[0].value", "secrets[0]", "smtp_password"], "where")
        try expectEqual(clean["a"]["pin"].number, 7, "other values stay")
        try expectEqual(clean["passwordProtected"].bool, true, "a setting about a password stays")
        try expectEqual(finder.sweep("see abc-123-x, 12345678").text, "see [REDACTED:token], [REDACTED:password]", "searched elsewhere")
    }

    func test_ordinaryTextIsLeftAlone() throws {
        for text in ["body { --token-color: #a1b2c3; key-frames: 12px } @keyframes spin2 { }", "basic information about bearer bonds",
                     "<input type=\"password\" name=\"password\" placeholder=\"Password\">", "password = document.getElementById('p1').value;",
                     "{\"key\": \"homepage-banner-2026-winter\", \"passwordHint\": \"the usual\", \"type\": \"password\"}",
                     "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">", "https://example.com/2026/12/30/a-long-title-with-9-words?page=2",
                     "if (password == other1) { token = next(); }", "monkey: \"aB3dE5fG7hJ9kL2mN4pQ\"", "\"password\": \"\", \"apiKey\": null, 'secret': '${SECRET}'"] {
            var finder = WebsiteSecrets()
            let (clean, findings) = finder.redact(text, isProse: false)
            try expect(clean == text && findings.isEmpty, "changed: \(clean)")
        }
    }

    func test_secretsLeaveNoTrace() throws {
        try withDesk { desk in
            try fill(desk)
            var all = Self.secrets.map(\.2)
            for (index, (_, around, secret)) in Self.secrets.enumerated() {
                try desk.put("code-injection/snippet-\(index).html", around.replacingOccurrences(of: "§", with: secret))
            }
            let quoted = "pa\"ss/w\\1"
            all += [quoted, "swept-value-77"]
            try desk.put("site-settings.json", String(decoding: try WebsiteJSON.encode(["smtpPassword": quoted, "clientSecret": "swept-value-77"]), as: UTF8.self))
            // The same values where nothing says what they are, and in the name of a file.
            try desk.put("pages/a-note.md", "Remember swept-value-77 for later")
            try desk.put("pages/swept-value-77.json", String(decoding: try WebsiteJSON.encode(["note": "x \(quoted) y"]), as: UTF8.self))
            try desk.put("strange-swept-value-77.exe", "x")

            // The words `status` and `import-panel` print, too.
            let logBefore = (try? String(contentsOf: Log.logURL, encoding: .utf8)) ?? ""
            let (output, isDone) = desk.run("import-panel", desk.kit.path, "--site", "demo", "--confirm-unencrypted")
            try expect(isDone, output)
            let log = try String(contentsOf: Log.logURL, encoding: .utf8).dropFirst(logBefore.count)
            try expectText(String(log), "panel settings imported")
            let stored = try desk.stored()
            let escaped = "pa\\\"ss/w\\\\1"
            for secret in all + [escaped] {
                try expect(!stored.contains(secret), "stored: \(secret)")
                try expect(!output.contains(secret) && !log.contains(secret), "printed or logged: \(secret)")
            }
            let panel = WebsitePanel.read(in: desk.archive.current)!
            let list = try String(contentsOf: desk.panelFolder.appendingPathComponent("REENTER.md"), encoding: .utf8)
            for (index, (kind, _, _)) in Self.secrets.enumerated() { try expectText(list, "| code-injection/snippet-\(index).html | \(kind == .personal ? "1 valore" : "riga ")", kind.title) }
            try expectText(list, "| site-settings.json | smtpPassword | password |", "| pages/a-note.md | riga 1 |")
            try expectText(output, "\(panel.toReenter) da reinserire", "REENTER.md")
            try expectEqual(panel.redactions.count - panel.toReenter, 1, "a visitor's address is not to be typed again")
            try expectText(try desk.text("pages/a-note.md"), "Remember [REDACTED:token] for later")
        }
    }

    // MARK: - Kits

    func test_fullKit() throws {
        try withDesk { desk in
            try fill(desk)
            try desk.put(".DS_Store", "x")
            let panel = try desk.load()
            for section in panel.sections {
                try expectEqual(section.status, .captured, "\(section.section): \(section.notes)")
                try expect(!section.isOld(now: desk.now), "recent")
            }
            try expectEqual(panel.summary, "importate il 15 gen 2027, 9 sezioni su 9, 0 da reinserire", "never called complete")
            try expect(panel.refused.isEmpty && panel.unknown.isEmpty && panel.redactions.isEmpty, "\(panel.refused) \(panel.unknown) \(panel.redactions)")
            try expectEqual(panel.pictures, 1, "pictures nobody can check are counted")
            try expectEqual(try desk.text("design/custom.css"), "body { color: #123456 }", "as it was")
            try expect(panel.kit.first { $0.original == "code-injection/header.html" }?.path.hasSuffix(".txt") == true, "a page is not opened by a double click")
            try expectEqual(WebsitePanel.read(in: desk.archive.current), panel, "read back")
            try expectEqual(try WebsitePanel.problems(in: desk.archive.current), [], "matches its list")
            let mode = try FileManager.default.attributesOfItem(atPath: desk.panelFolder.path + "/REENTER.md")[.posixPermissions] as? Int
            try expectEqual(mode, 0o600, "only for the user")

            let filter = ExcludeFilter(patterns: defaultExcludePatterns)
            for path in try FileManager.default.subpathsOfDirectory(atPath: desk.panelFolder.path) {
                let full = desk.archive.relativePath(home: desk.box.home) + "/panel/" + path
                try expect(!filter.isExcluded(relativePath: full) && !filter.shouldSkipDirectory(relativePath: full), "excluded from the backup: \(path)")
            }
            try FileManager.default.removeItem(at: desk.archive.current.appendingPathComponent(panel.kit[0].path))
            try desk.put("x", "")
            try Data().write(to: desk.panelFolder.appendingPathComponent("extra"))
            try expectEqual(try WebsitePanel.problems(in: desk.archive.current).sorted(), [panel.kit[0].path, "panel/extra"].sorted(), "missing and not listed")
        }
    }

    func test_partialAndOldKits() throws {
        try withDesk { desk in
            try desk.put("manifest.json", #"{"date": "2027-01-10", "sections": {"design": {"status": "captured", "date": "2026-09-01"}, "pages": "partial", "forms": "captured", "redirects": "captured"}}"#)
            try desk.put("design/custom.css", "a {}")
            try desk.put("pages/home.json", #"{"slug": "home"}"#)
            try desk.put("redirects.txt", "/a -> /b")
            try desk.put("domains.json", "{broken")
            try desk.put("exports/site.xml", "<rss/>")
            try desk.put("exports/run.sh", "echo no")
            try desk.put("exports/empty.txt", " \n")
            try desk.put("integrations.json", #"[{"name": "Analytics"}]"#)
            try desk.put("notes/other.txt", "x")
            let panel = try desk.load()
            let states = Dictionary(uniqueKeysWithValues: panel.sections.map { ($0.section, WebsitePanel.describe($0, now: desk.now)) })
            try expectEqual(states[.design], "raccolta il 1 set 2026, più vecchia di 90 giorni", "old")
            try expectEqual(states[.pages], "parziale il 10 gen 2027", "declared")
            try expectEqual(states[.redirects], "raccolta il 10 gen 2027", "whole")
            try expectEqual(states[.integrations], "parziale il 10 gen 2027", "the kit does not say it is whole")
            for missing in [WebsitePanelSection.siteSettings, .codeInjection, .forms, .domains] { try expectEqual(states[missing], "mancante", "\(missing)") }
            try expectEqual(section(panel, .forms).notes, ["il kit la dichiara, ma non c'è"], "declared and absent")
            try expectEqual(section(panel, .exports).notes.first, "2 file lasciati fuori", "a program and an empty file")
            try expectEqual(panel.unknown, ["notes"], "said, not copied")
            try expectEqual(panel.refused.map(\.file), ["domains.json", "exports/empty.txt", "exports/run.sh"].sorted { a, b in
                panel.refused.firstIndex { $0.file == a }! < panel.refused.firstIndex { $0.file == b }!
            }, "refused")
            try expectText(panel.summary, "5 sezioni su 9")
            try expect(try !desk.stored().contains("echo no"), "a program is not copied")

            // Time passes after the import too.
            try expect(section(panel, .pages).isOld(now: desk.now.addingTimeInterval(100 * 86_400)), "old three months later")

            // No date in the kit: the one of the files. A date still to come is not believed.
            for text in [#"{"sections": {"design": "captured"}}"#, #"{"date": "2099-01-01", "sections": {"design": "captured"}}"#] {
                try desk.reset()
                try desk.put("manifest.json", text)
                try desk.put("design/custom.css", "a {}")
                let old = desk.now.addingTimeInterval(-91 * 86_400)
                try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: desk.kit.path + "/design/custom.css")
                let design = section(try desk.load(), .design)
                try expectEqual(design.date, old, "from the file")
                try expect(design.isOld(now: desk.now), "old")
            }
        }
    }

    func test_responsesAndPeopleAreRefused() throws {
        let person = #"{"name": "Mario", "email": "mario@example.org"}"#
        let bad: [(String, String)] = [
            ("forms.json", #"{"forms": [{"name": "Contact", "responses": [{"a": "secret answer"}]}]}"#),
            ("forms.json", #"[{"name": "Contact", "fields": [{"label": "Name", "value": "secret answer"}]}]"#),
            ("forms.json", #"[{"name": "Contact", "fields": {"Name": "secret answer"}}]"#),
            ("forms.json", #"[{"name": "Contact", "storage": {"rows": [["a", ["secret answer"]]]}}]"#),
            ("forms.json", #"[{"name": "Contact", "description": "x", "title": "mario@example.org"}]"#),
            ("forms.json", #"[{"name": "Contact", "entries": ["secret answer"]}]"#),
            ("pages/contact.json", #"{"form": {"submissions": [{"a": "secret answer"}]}}"#),
            ("pages/contact.json", "{\"entries\": [\(person)]}"),
            ("site-settings.json", #"{"donors": ["secret answer"]}"#),
            ("site-settings.json", "{\"team\": [\(person), \(person)]}"),
            ("exports/form.csv", "Submitted On,Name,Message\n2027-01-01,Mario,secret answer\n"),
            ("exports/data.csv", "a,b\n1,m1@example.org\n2,m2@example.org\n3,m3@example.org\n"),
            ("exports/form-submissions.txt", "secret answer"),
            ("exports/data.xml", "<root><donation>secret answer</donation></root>"),
            ("pages/list.txt", "Email;Nome\nmario@example.org;Mario\n"),
        ]
        for (name, text) in bad {
            try withDesk { desk in
                try desk.put("design/custom.css", "a {}")
                try desk.put(name, text)
                let panel = try desk.load()
                try expectEqual(panel.refused.map(\.file), [name], "refused: \(text)")
                try expect(!panel.refused[0].reason.isEmpty && !panel.refused[0].reason.contains("@"), "says why")
                let stored = try desk.stored()
                for part in ["secret answer", "mario", "Mario", "m1@"] { try expect(!stored.contains(part), "\(part) stored from \(text)") }
            }
        }
        try withDesk { desk in
            try desk.put("exports/products.csv", "Product ID,Title,Price\n1,Mug,10\n")
            try desk.put("pages/blog.json", #"{"entries": [{"title": "One"}], "responses": [], "commentsEnabled": true}"#)
            try expect(try desk.load().refused.isEmpty, "ordinary tables and lists pass")
        }
    }

    func test_nothingOutsideTheKitIsRead() throws {
        try withDesk { desk in
            try SafetyTests().write("outside-text", to: desk.box.root.path + "/outside/secret.css")
            let outside = desk.box.root.path + "/outside"
            // A folder whose name only starts like the kit is outside too.
            try SafetyTests().write("outside-text", to: desk.box.root.path + "/kit-other/x.css")
            for (name, target) in [("design/a.css", outside + "/secret.css"), ("design/a.css", "../../outside/secret.css"), ("design/a.css", "../../kit-other/x.css"),
                                   ("design/deep", outside), ("pages", outside), ("stranger", outside), ("design/a.css", "/nowhere/at/all"), ("manifest.json", "/etc/hosts")] {
                try desk.reset()
                try desk.put("design/custom.css", "a {}")
                try desk.link(name, to: target)
                try expectError(.escaping(name)) { try desk.load() }
                try expect(!FileManager.default.fileExists(atPath: desk.archive.folder.path), "nothing written for \(name)")
            }

            try desk.reset()
            try desk.put("design/custom.css", "a {}")
            try desk.link("design/again.css", to: "custom.css")
            try expect(mkfifo(desk.kit.path + "/design/pipe.css", 0o600) == 0, "a pipe")
            try desk.put("design/fake.png", "<script>")
            try desk.put("design/zero.css", Data([0x61, 0, 0x62]))
            try desk.put("design/a|b\n`c`.css", "b {}")
            let panel = try desk.load()
            try expectEqual(Set(panel.refused.map(\.file)), ["design/again.css", "design/pipe.css", "design/fake.png", "design/zero.css"], "not followed, not waited for, not believed")
            try expectEqual(Set(panel.kit.map(\.original)), ["design/custom.css", "design/a?b??c?.css"], "names are only text")
            for file in panel.kit { try expect(WebsiteLayout.isAllowed(file.path), file.path) }
            for path in ["panel/../index.json", "panel/files/../../x", "panel/files/x.txt", "panel/other.md", "panel/files/\(desk.archive.siteID).sh"] {
                try expect(!WebsiteLayout.isAllowed(path), "allowed: \(path)")
            }

            try desk.reset()
            try desk.put("random.txt", "x")
            try expectError(.nothingUsable) { try desk.load() }
            try expectEqual(WebsitePanel.read(in: desk.archive.current), panel, "the last import is still there")
            try FileManager.default.removeItem(at: desk.kit)
            try expectError(.notAFolder) { try desk.load() }
        }
    }

    func test_sizeLimits() throws {
        try withDesk { desk in
            try desk.put("design/custom.css", "a {}")
            try desk.put("design/big.css", String(repeating: "a", count: 200))
            desk.limits.text = 100
            try expectEqual(try desk.load().refused.map(\.file), ["design/big.css"], "one file")
            desk.limits.total = 3
            do { try desk.load(); try fail("too big") } catch WebsitePanelKitError.tooBig {}
            desk.limits = .init()
            desk.limits.entries = 2
            do { try desk.load(); try fail("too many") } catch WebsitePanelKitError.tooBig {}
            desk.limits = .init()
            try desk.put("design/" + String(repeating: "d/", count: 12) + "x.css", "a {}")
            try expectText(try desk.load().refused.map(\.reason).joined(), "troppe cartelle")
        }
    }

    // MARK: - Import

    func test_unencryptedBackupNeedsAYes() throws {
        try withDesk { desk in
            try fill(desk)
            let (refusal, isDone) = desk.run("import-panel", desk.kit.path, "--site", "demo")
            try expect(!isDone, "refused")
            try expectText(refusal, "non è cifrato", "--confirm-unencrypted")
            try expect(!FileManager.default.fileExists(atPath: desk.archive.folder.path), "nothing written")
            for wrong in [["import-panel"], ["import-panel", desk.kit.path], ["import-panel", "--site", "demo"]] {
                try expect(!(wrong.count == 1 ? desk.run(wrong[0]) : wrong.count == 2 ? desk.run(wrong[0], wrong[1]) : desk.run(wrong[0], wrong[1], wrong[2])).isDone, "\(wrong)")
            }
            try expectText(desk.run("import-panel", desk.kit.path, "--site", "other").text, "Nessun sito si chiama")

            let confirmed = desk.run("import-panel", desk.kit.path, "--site", "demo", "--confirm-unencrypted")
            try expect(confirmed.isDone, confirmed.text)
            try expectText(confirmed.text, "9 sezioni su 9", "non è cifrato", "prima copia completa del sito")
            try expectText(desk.run("status").text, "Impostazioni del pannello: importate il", "Design e CSS: raccolta")
            try expectText(desk.run("remove", "demo", "--delete-archive").text, "Comprese le impostazioni del pannello")

            // An image beside the snapshots does not make them encrypted.
            var settings = try Config.load(from: desk.config)
            settings.encryption = .init(container: "/Volumes/Disk/store.sparsebundle", volume: "MB4D-test")
            try expect(!settings.savesEncrypted, "the snapshots go elsewhere")
            settings.destination.path = "/Volumes/MB4D-test/MacBackup4Dev"
            try expect(settings.savesEncrypted, "inside the image")
            try settings.save(to: desk.config)
            let encrypted = desk.run("import-panel", desk.kit.path, "--site", "demo")
            try expect(encrypted.isDone && !encrypted.text.contains("non è cifrato"), encrypted.text)
        }
    }

    func test_importReplacesInOneStep() throws {
        try withDesk { desk in
            func inode(_ path: String) -> UInt64 { var info = stat(); return lstat(desk.archive.current.path + "/" + path, &info) == 0 ? UInt64(info.st_ino) : 0 }
            try fill(desk)
            let first = try desk.load()
            let css = WebsiteLayout.panelFile("design/custom.css", "css"), settings = WebsiteLayout.panelFile("site-settings.json", "json")
            let (cssBefore, settingsBefore) = (inode(css), inode(settings))

            try desk.put("site-settings.json", #"{"language": "en"}"#)
            try FileManager.default.removeItem(atPath: desk.kit.path + "/redirects.txt")
            desk.now.addTimeInterval(86_400)
            // Whatever stops it, the previous import is whole.
            desk.isBackupRunning = true
            try expectError(.backupRunning) { try desk.load() }
            desk.isBackupRunning = false
            do { try desk.load(rename: { _, _, _ in errno = EIO; return -1 }); try fail("the exchange failed") } catch let error as WebsiteArchiveError {
                try expectEqual(error, .system("renamex_np", EIO), "reported")
            }
            let lock = try desk.archive.lock()
            try expectText(desk.run("import-panel", desk.kit.path, "--site", "demo", "--confirm-unencrypted").text, "è in corso")
            close(lock)
            try expectEqual(WebsitePanel.read(in: desk.archive.current), first, "still the first")
            try expectEqual(try WebsitePanel.problems(in: desk.archive.current), [], "and whole")

            let second = try desk.load()
            try expectEqual(second.importedAt, desk.now, "the new date")
            try expectEqual(section(second, .redirects).status, .missing, "what is gone from the kit is gone")
            try expect(!FileManager.default.fileExists(atPath: desk.archive.current.path + "/" + WebsiteLayout.panelFile("redirects.txt", "txt")), "its file too")
            try expectEqual(inode(css), cssBefore, "an unchanged file is the same file")
            try expect(inode(settings) != settingsBefore, "a changed one is new")
            try expectEqual(try WebsitePanel.problems(in: desk.archive.current), [], "whole")
            try expectEqual(try FileManager.default.contentsOfDirectory(atPath: desk.archive.partial.path), [], "nothing left behind")
        }
    }

    func test_crawlsKeepTheImport() throws {
        try withDesk { desk in
            func crawl(_ text: String, importing: Bool = false) throws -> WebsiteManifest {
                let staging = try WebsiteStaging(archive: desk.archive, siteURL: Self.url)
                try staging.write(Data(text.utf8), to: WebsiteLayout.page(desk.archive.siteID, WebsiteLayout.rawHTML))
                try staging.record(WebsitePage(url: Self.url)!)
                do { try staging.write(Data(), to: "panel/REENTER.md"); try fail("a crawl wrote in the panel") } catch WebsiteArchiveError.invalidPath {}
                guard case .swapped(let manifest) = try staging.finish(adapter: "generic", toolVersion: "test",
                                                                       gate: .init(backupIsRunning: { false }, wait: { _ in })) else { throw TestFailure.failed("not swapped") }
                return manifest
            }
            // Before the first copy, and then through two of them.
            try fill(desk)
            let panel = try desk.load()
            for text in ["one", "two"] {
                let manifest = try crawl(text)
                try expect(!manifest.files.keys.contains { $0.hasPrefix("panel") }, "a list of its own")
                try expectEqual(WebsitePanel.read(in: desk.archive.current), panel, "kept by the crawl")
                try expectEqual(try manifest.problems(in: desk.archive.current), [], "all verified")
            }
            // A stray file does not stop the crawls, and goes away.
            try Data("x".utf8).write(to: desk.panelFolder.appendingPathComponent(".DS_Store"))
            let manifest = try crawl("three")
            try expectEqual(try manifest.problems(in: desk.archive.current), [], "left out")

            let file = desk.archive.current.appendingPathComponent(panel.kit[0].path)
            try FileManager.default.removeItem(at: file)
            try Data("altered".utf8).write(to: file)
            try expectEqual(try manifest.problems(in: desk.archive.current), [panel.kit[0].path], "damage is seen by `verify`")
        }
    }

    func test_macBackupSavesEveryFile() throws {
        try withDesk { desk in
            try fill(desk)
            try desk.load()
            let relative = desk.archive.relativePath(home: desk.box.home)
            let result = try SafetyTests().runEngine(SafetyTests().config(desk.box, sources: [relative]), desk.box)
            try expect(result.manifest.complete, "complete: \(result.manifest.incompleteReasons)")
            let saved = result.snapshot.appendingPathComponent(relative)
            try expectEqual(Set(try WebsiteTree.paths(in: saved)), Set(try WebsiteTree.paths(in: desk.archive.current)), "every file")
            try expectEqual(try WebsitePanel.problems(in: saved), [], "as imported")
        }
    }

    func test_windowShowsEachSection() throws {
        try withDesk { desk in
            let reader = WebsiteOverviewReader()
            func row() throws -> WebsiteOverview { reader.read(try Config.load(from: desk.config), home: desk.box.home, now: desk.now)[0] }
            try expectText(try row().panelText, "Non importate")
            try fill(desk)
            try desk.put("code-injection/header.html", "<script>var apiKey = 'zz-11-yy'</script>")
            try desk.load()
            var site = try row()
            try expectEqual(site.panelText, "Importate il 15 gen 2027, 9 sezioni su 9, 1 da reinserire", "summary")
            try expectEqual(site.panel?.needsLook(now: desk.now), false, "nothing to look at")
            try expectEqual(site.panel?.needsLook(now: desk.now.addingTimeInterval(100 * 86_400)), true, "old three months later")
            try expect(site.isBackupPlain, "the disk can be read by anybody")
            try expect(!site.needsAttention(now: desk.now), "never an alarm in the menu")
            try Data("{".utf8).write(to: WebsitePanel.file(in: desk.archive.current), options: .atomic)
            site = try row()
            try expect(site.panel == nil && site.isPanelDamaged, "damaged is not the same as never imported")
        }
    }
}
