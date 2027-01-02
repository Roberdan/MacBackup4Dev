import Foundation
import Network
import UniformTypeIdentifiers

/// Shows a saved copy in the browser: only to this Mac, only to read. No script runs, not even the site's
/// own: here there is no isolated renderer around them.
final class WebsitePreview: @unchecked Sendable {
    struct Answer {
        var status = 200
        var type = "text/html; charset=utf-8"
        var body = Data()
        var headers: [String: String] = [:]
    }

    /// Our own addresses; a site has none like these.
    static let files = "/-macbackup4dev-/files/", list = "/-macbackup4dev-/pages"
    static let policy = "default-src 'none'; img-src 'self' data:; style-src 'self' data: 'unsafe-inline'; font-src 'self' data:; media-src 'self'; form-action 'none'; base-uri 'none'; frame-ancestors 'none'"

    private let folder: URL
    private let queue = DispatchQueue(label: "com.roberdan.macbackup4dev.website-preview")
    private var copy: WebsiteCopy   // only on `queue`
    private var stamp: [Int]         // only on `queue`
    private var failure: String?     // only on `queue`
    private var connections: [ObjectIdentifier: NWConnection] = [:]   // only on `queue`
    private var isStopped = false    // only on `queue`
    /// The listener and every connection, until the system has let go of them.
    private let open = DispatchGroup()
    private var listener: NWListener?
    private(set) var port: UInt16 = 0

    init(_ folder: URL) throws {
        self.folder = folder
        stamp = Self.stamp(folder)
        copy = try WebsiteCopy(folder)
    }

    /// Which list of files is there now. Reading it whole at every picture of a page would take seconds.
    private static func stamp(_ folder: URL) -> [Int] {
        var info = stat()
        guard lstat(folder.appendingPathComponent(WebsiteLayout.manifest).path, &info) == 0 else { return [] }
        return [Int(info.st_ino), info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
    }

    var address: URL { URL(string: "http://127.0.0.1:\(port)/")! }

    /// Returns when the address answers.
    func start() throws {
        let parameters = NWParameters.tcp
        // Not every interface with a filter: this address and no other.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.acceptLocalOnly = true
        let listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self, open] state in
            switch state {
            case .ready: ready.signal()
            case .failed(let error): self?.failure = error.localizedDescription; ready.signal()
            case .cancelled: open.leave()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, !self.isStopped else { return connection.cancel() }
            self.accept(connection)
        }
        open.enter()
        listener.start(queue: queue)
        self.listener = listener
        guard ready.wait(timeout: .now() + 10) == .success, queue.sync(execute: { failure }) == nil, let port = listener.port?.rawValue, port > 0 else {
            stop()
            throw CLIHandler.err("L'anteprima non è partita: \(queue.sync { failure } ?? "nessuna porta libera su 127.0.0.1")")
        }
        self.port = port
    }

    /// Returns when nothing is open any more. Not to be called on `queue`.
    func stop() {
        guard let listener else { return }
        self.listener = nil
        listener.cancel()
        queue.sync {
            isStopped = true
            for connection in connections.values { connection.cancel() }
        }
        if open.wait(timeout: .now() + 5) == .timedOut { Log.warn("Website: the preview did not close all its connections") }
    }

    // MARK: - Connection

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        open.enter()
        connection.stateUpdateHandler = { [weak self, weak connection, open] state in
            switch state {
            case .failed: connection?.cancel()
            case .cancelled:
                connection?.stateUpdateHandler = nil
                self?.connections[id] = nil
                open.leave()
            default: break
            }
        }
        connection.start(queue: queue)
        // A browser opens connections it may never use.
        queue.asyncAfter(deadline: .now() + 60) { [weak connection] in connection?.cancel() }
        receive(connection, Data())
    }

    private func receive(_ connection: NWConnection, _ head: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            let head = head + (data ?? Data())
            if let end = head.range(of: Data("\r\n\r\n".utf8)) {
                let answer = self.answer(String(decoding: head[..<end.lowerBound], as: UTF8.self))
                connection.send(content: answer, completion: .contentProcessed { _ in connection.cancel() })
            } else if error != nil || isComplete || head.count > 32_768 {
                connection.cancel()
            } else { self.receive(connection, head) }
        }
    }

    private func answer(_ head: String) -> Data {
        let lines = head.components(separatedBy: "\r\n"), first = lines[0].components(separatedBy: " ")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        var answer = first.count == 3 ? respond(first[0], first[1], headers) : Self.page(400, "Richiesta non valida")
        let length = answer.body.count
        if first[0] == "HEAD" { answer.body = Data() }
        let own: [String: String] = [
            "Content-Type": answer.type, "Content-Length": "\(length)", "Connection": "close", "Cache-Control": "no-store",
            "Content-Security-Policy": Self.policy, "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer",
            "X-DNS-Prefetch-Control": "off", "Cross-Origin-Resource-Policy": "same-origin",
        ]
        let all: [String: String] = own.merging(answer.headers) { $1 }
        let fields: [String] = all.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)\r\n" }
        let text: String = "HTTP/1.1 \(answer.status) \(answer.status < 400 ? "OK" : "No")\r\n\(fields.joined())\r\n"
        return Data(text.utf8) + answer.body
    }

    // MARK: - Answers

    private func respond(_ method: String, _ target: String, _ headers: [String: String]) -> Answer {
        // A name that leads here is how another site would read this one.
        guard let host = headers["host"], ["127.0.0.1:\(port)", "localhost:\(port)"].contains(host) else { return Self.page(403, "Indirizzo non ammesso") }
        guard ["GET", "HEAD"].contains(method) else {
            var answer = Self.page(405, "L'anteprima si può solo leggere")
            answer.headers["Allow"] = "GET, HEAD"
            return answer
        }
        guard Self.isSafe(target) else { return Self.page(400, "Indirizzo non valido") }
        do {
            // A crawl may have finished in the meantime.
            let now = Self.stamp(folder)
            if now != stamp { (copy, stamp) = (try WebsiteCopy(folder), now) }
            return try autoreleasepool {
                if target.hasPrefix(Self.files) { return try file(String(target.dropFirst(Self.files.count)), headers["range"]) }
                if target == Self.list { return list() }
                return try page(target)
            }
        } catch { return Self.page(404, error.localizedDescription) }
    }

    /// The path never becomes a file name; this refuses who tries anyway.
    static func isSafe(_ target: String) -> Bool {
        guard target.hasPrefix("/"), !target.hasPrefix("//") else { return false }
        var path = String(target.prefix { $0 != "?" })
        // Encoded once, or twice.
        for _ in 0..<3 {
            if path.contains("\\") || path.contains("\0") || path.split(separator: "/").contains(where: { $0 == ".." }) { return false }
            guard let decoded = path.removingPercentEncoding, decoded != path else { break }
            path = decoded
        }
        return true
    }

    private func page(_ target: String) throws -> Answer {
        guard let url = copy.site.resolve(target), copy.isOwn(url) else { return missing(target) }
        let page = copy[url.id]
        if page?.status == .redirect,
           let next = try? copy.json(WebsiteRedirectList.self, "site/redirects.json").redirects.first(where: { WebsiteURL($0.from)?.id == url.id })?.to,
           let to = WebsiteURL(next), copy.isOwn(to), to.id != url.id, let path = to.localPath {
            return Answer(status: 302, headers: ["Location": path])
        }
        guard let page, page.status == .ok else {
            return page == nil && url.id == copy.site.id ? list() : missing(url.absolute)
        }
        let (details, html, base) = try read(page)
        let rewriter = rewriter(page.id, details, html, base)
        return Answer(body: Data(try rewriter.page(head: "<meta charset=\"utf-8\">").utf8))
    }

    private func read(_ page: WebsitePage) throws -> (WebsitePageDetails, WebsiteHTML, WebsiteURL) {
        let details = try copy.json(WebsitePageDetails.self, copy.path(page, "page.json"))
        guard let url = WebsiteURL(details.url) else { throw WebsiteArchiveError.invalidPage(details.url) }
        return (details, WebsiteHTML(try copy.data(copy.path(page, WebsiteLayout.rawHTML)), contentType: details.contentType ?? ""), url)
    }

    private func rewriter(_ id: String, _ details: WebsitePageDetails, _ html: WebsiteHTML, _ url: WebsiteURL) -> WebsitePageRewriter {
        WebsitePageRewriter(details, html, base: WebsiteReferences(html, base: url).base, assets: copy.assets, use: .reading,
                            link: { [copy] in copy.isOwn($0) ? $0.localPath : nil }) { _, asset, _, _ in Self.files + id + "/" + asset.sha256 }
    }

    /// `<page>/<hash>`: a style sheet needs the page to know which file each of its addresses is.
    private func file(_ name: String, _ range: String?) throws -> Answer {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, WebsiteLayout.isHex(parts[0], 32), WebsiteLayout.isHex(parts[1], 64), let page = copy[parts[0]], page.status == .ok,
              let asset = copy.assets[parts[1]] else { return missing(name) }
        let ext = WebsitePageRewriter.fileExtension(asset)
        if ext == "css" {
            let (details, html, url) = try read(page)
            guard let address = details.assets.first(where: { $0.sha256 == asset.sha256 }).flatMap({ WebsiteURL($0.url) }) else { return missing(name) }
            let text = String(decoding: try copy.data(asset.path), as: UTF8.self)
            return Answer(type: "text/css; charset=utf-8", body: Data(try rewriter(page.id, details, html, url).css(text, base: address, isStyleSheet: true).utf8))
        }
        // What the browser must not guess: a page or a program is only a file to download.
        let type = ["bin", "js", "xml"].contains(ext) ? nil : UTType(filenameExtension: ext)?.preferredMIMEType
        let data = try Data(contentsOf: copy.file(asset.path), options: .mappedIfSafe)
        var answer = Answer(type: type ?? "application/octet-stream", body: data, headers: ["Accept-Ranges": "bytes"])
        // Safari plays a video only in pieces.
        if let range, let piece = Self.piece(range, of: data.count) {
            answer.status = 206
            answer.body = data.subdata(in: piece)
            answer.headers["Content-Range"] = "bytes \(piece.lowerBound)-\(piece.upperBound - 1)/\(data.count)"
        }
        return answer
    }

    static func piece(_ range: String, of count: Int) -> Range<Int>? {
        let ends = range.hasPrefix("bytes=") ? range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false) : []
        guard ends.count == 2, count > 0 else { return nil }
        if ends[0].isEmpty { return Int(ends[1]).flatMap { $0 > 0 ? max(0, count - $0)..<count : nil } }
        guard let start = Int(ends[0]), start >= 0, start < count else { return nil }
        if ends[1].isEmpty { return start..<count }
        guard let last = Int(ends[1]), last >= start else { return nil }
        return start..<min(last, count - 1) + 1
    }

    private static func escape(_ text: String) -> String {
        [("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;")].reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }

    private static func page(_ status: Int, _ title: String, _ content: String = "") -> Answer {
        let style = "body{font:16px -apple-system,sans-serif;max-width:46em;margin:3em auto;padding:0 1em;color-scheme:light dark}li{margin:.3em 0}"
        return Answer(status: status, body: Data("<!doctype html><html lang=\"it\"><meta charset=\"utf-8\"><title>\(escape(title))</title><style>\(style)</style><h1>\(escape(title))</h1>\(content)".utf8))
    }

    private func missing(_ address: String) -> Answer {
        Self.page(404, "Non è nella copia", "<p>\(Self.escape(address))</p><p><a href=\"\(Self.list)\">Tutte le pagine salvate</a></p>")
    }

    private func list() -> Answer {
        let rows = copy.pages.filter { $0.status == .ok }.compactMap { page in
            WebsiteURL(page.url)?.localPath.map { "<li><a href=\"\(Self.escape($0))\">\(Self.escape(page.title.isEmpty ? $0 : page.title))</a>" }
        }
        return Self.page(200, "Pagine salvate: \(rows.count)", "<ul>\(rows.joined())</ul>")
    }
}
