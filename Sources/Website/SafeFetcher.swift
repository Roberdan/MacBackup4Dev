import Foundation

/// The only network path of the website feature. It can say GET and HEAD and nothing else, carries no
/// cookie, cache or credential, and answers with one response at a time: a redirect is returned,
/// never followed, so every hop comes back through the same checks.
///
/// Used by one thread at a time; `fetch` blocks.
final class SafeFetcher {
    enum Method: String { case get = "GET", head = "HEAD" }

    struct Response {
        let status: Int
        let contentType: String
        let location: String?
        let retryAfter: String?
        let size: Int64
        let validator: WebsiteValidator?
    }

    enum Failure: LocalizedError, Equatable {
        case refused(String), unreachable(String), timedOut, tooLarge(Int64), siteTooLarge(Int64), cancelled

        var errorDescription: String? {
            switch self {
            case .refused(let why): return "Indirizzo non ammesso: \(why)"
            case .unreachable(let why): return "Il sito non risponde: \(why)"
            case .timedOut: return "Il sito non ha risposto in tempo"
            case .tooLarge(let limit): return "File più grande del limite di \(limit >> 20) MB"
            case .siteTooLarge(let limit): return "Raggiunto il limite di \(limit >> 20) MB per il sito"
            case .cancelled: return "Copia interrotta"
            }
        }
    }

    struct Limits {
        /// Without any new byte.
        var idle: TimeInterval = 30
        /// For a whole answer.
        var total: TimeInterval = 20 * 60
        var siteBytes: Int64 = 5 << 30
    }

    /// The world outside, replaced only by tests. The checks are not in here: a test can send an
    /// allowed address to its own server, nobody can switch the checks off.
    struct Boundary {
        var resolve: (String) throws -> [WebsiteAddress] = WebsiteAddress.resolve
        var connectTo: (URL) -> URL = { $0 }
        var now: () -> Date = { Date() }
        var sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    }

    static func userAgent(_ version: String) -> String { "\(AppIdentity.name)/\(version) (website backup; read-only)" }

    /// Hosts (with the port, when unusual) that may be asked.
    var hosts: Set<String>
    /// One more, while a single file is asked that the site keeps elsewhere (a font, the cover of a video).
    var guest: String?
    /// Seconds between the start of two requests.
    var interval: TimeInterval
    private(set) var received: Int64
    private let limits: Limits
    private let boundary: Boundary
    private let isCancelled: () -> Bool
    private let session: URLSession
    private let transfer = Transfer()
    private var lastRequest: Date?

    init(hosts: Set<String>, interval: TimeInterval, version: String, received: Int64 = 0, limits: Limits = Limits(),
         boundary: Boundary = Boundary(), isCancelled: @escaping () -> Bool = { false }) {
        self.hosts = hosts
        self.interval = interval
        self.received = received
        self.limits = limits
        self.boundary = boundary
        self.isCancelled = isCancelled
        let settings = URLSessionConfiguration.ephemeral
        settings.httpCookieStorage = nil
        settings.httpCookieAcceptPolicy = .never
        settings.httpShouldSetCookies = false
        settings.urlCache = nil
        settings.urlCredentialStorage = nil
        settings.httpMaximumConnectionsPerHost = 1
        settings.timeoutIntervalForRequest = limits.idle
        settings.timeoutIntervalForResource = limits.total
        settings.httpAdditionalHeaders = ["User-Agent": Self.userAgent(version)]
        session = URLSession(configuration: settings, delegate: transfer, delegateQueue: nil)
    }

    /// The session keeps its delegate alive until told otherwise. Its connections close on other threads:
    /// waited for, so that nothing of a crawl is still open once it is over.
    deinit {
        session.invalidateAndCancel()
        _ = transfer.ended.wait(timeout: .now() + 5)
    }

    var isFull: Bool { received >= limits.siteBytes }

    /// One request. With `unlessStill` the server may answer 304, "you already have it". The body of a 2xx answer goes to `file`; any other body is thrown away.
    func fetch(_ address: WebsiteURL, method: Method = .get, to file: URL? = nil, maxBytes: Int64 = 200 << 20,
               unlessStill validator: WebsiteValidator? = nil) throws -> Response {
        let url = try checked(address)
        guard !isFull else { throw Failure.siteTooLarge(limits.siteBytes) }
        try waitForTurn()
        // Last thing before connecting: a name may lead elsewhere since the previous request.
        let addresses = try boundary.resolve(address.host)
        guard !addresses.isEmpty else { throw Failure.unreachable(address.host) }
        guard addresses.allSatisfy(\.isPublic) else { throw Failure.refused("\(address.host) porta a una rete privata") }

        var request = URLRequest(url: boundary.connectTo(url))
        request.httpMethod = method.rawValue
        request.httpShouldHandleCookies = false
        if let tag = validator?.etag { request.setValue(tag, forHTTPHeaderField: "If-None-Match") }
        if let date = validator?.lastModified { request.setValue(date, forHTTPHeaderField: "If-Modified-Since") }
        let siteLeft = limits.siteBytes - received
        try transfer.begin(file: method == .get ? file : nil, limit: min(maxBytes, siteLeft))
        let task = session.dataTask(with: request)
        task.resume()
        while transfer.finished.wait(timeout: .now() + 0.2) == .timedOut {
            if isCancelled() { task.cancel() }
        }
        transfer.close()
        received += transfer.size
        // An answer that arrived whole is kept: the crawl stops before the next request.
        if (transfer.error as? URLError)?.code == .cancelled, isCancelled() { throw Failure.cancelled }
        if let error = transfer.writeError { throw error }
        if transfer.isOverLimit {
            guard siteLeft <= maxBytes else { throw Failure.tooLarge(maxBytes) }
            received = limits.siteBytes
            throw Failure.siteTooLarge(limits.siteBytes)
        }
        guard let response = transfer.response, transfer.error == nil || transfer.isDiscarded else {
            if (transfer.error as? URLError)?.code == .timedOut { throw Failure.timedOut }
            throw Failure.unreachable(transfer.error?.localizedDescription ?? "risposta non valida")
        }
        return Response(status: response.statusCode, contentType: response.value(forHTTPHeaderField: "Content-Type") ?? "",
                        location: response.value(forHTTPHeaderField: "Location").map(Self.utf8),
                        retryAfter: response.value(forHTTPHeaderField: "Retry-After"), size: transfer.size,
                        validator: WebsiteValidator(etag: response.value(forHTTPHeaderField: "ETag"),
                                                    lastModified: response.value(forHTTPHeaderField: "Last-Modified")))
    }

    /// Waits in short steps, so that a stop does not have to wait 15 minutes.
    func pause(_ seconds: TimeInterval) throws {
        var left = seconds
        while left > 0 {
            if isCancelled() { throw Failure.cancelled }
            boundary.sleep(min(left, 1))
            left -= 1
        }
        if isCancelled() { throw Failure.cancelled }
    }

    /// Clamped both ways: a clock moved by hand must cause neither a burst nor an endless wait.
    private func waitForTurn() throws {
        let elapsed = lastRequest.map { boundary.now().timeIntervalSince($0) } ?? interval
        try pause(min(interval, max(0, interval - elapsed)))
        lastRequest = boundary.now()
    }

    private func checked(_ address: WebsiteURL) throws -> URL {
        guard address.absolute.hasPrefix("https://") else { throw Failure.refused("\(address.absolute) non è https") }
        guard hosts.contains(address.authority) || guest == address.authority else { throw Failure.refused("\(address.authority) non fa parte del sito") }
        guard !Self.isForbidden(address) else { throw Failure.refused("\(address.path) è riservato") }
        // Two readings of one address must agree on who is asked.
        guard let url = URL(string: address.absolute), url.host?.lowercased() == address.host, url.user == nil else {
            throw Failure.refused(address.absolute)
        }
        return url
    }

    /// The control panel and the programming interfaces of a site, however they are spelled.
    static func isForbidden(_ address: WebsiteURL) -> Bool {
        var path = address.path
        for _ in 0..<4 {
            guard let decoded = path.removingPercentEncoding, decoded != path else { break }
            path = decoded
        }
        return path.lowercased().split(whereSeparator: { $0 == "/" || $0 == "\\" }).contains {
            ["config", "api"].contains($0.prefix { $0 != ";" })
        }
    }

    /// A raw UTF-8 header is handed over as Latin-1.
    private static func utf8(_ header: String) -> String {
        header.data(using: .isoLatin1).flatMap { String(data: $0, encoding: .utf8) } ?? header
    }
}

/// What a server gave to recognise one version of a file, to be repeated to it as it was.
struct WebsiteValidator: Codable, Equatable {
    var etag: String?
    var lastModified: String?

    /// Nil when there is nothing that can be repeated.
    init?(etag: String?, lastModified: String?) {
        func usable(_ text: String?) -> String? {
            guard let text, !text.isEmpty, text.utf8.count <= 512, text.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
            return text
        }
        self.etag = usable(etag)
        self.lastModified = usable(lastModified)
        if self.etag == nil, self.lastModified == nil { return nil }
    }
}

/// The answer being received. Written on the session's queue, read by the fetcher only after `finished`.
private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let finished = DispatchSemaphore(value: 0)
    /// The session is over.
    let ended = DispatchSemaphore(value: 0)
    private(set) var response: HTTPURLResponse?
    private(set) var size: Int64 = 0
    private(set) var error: Error?
    private(set) var writeError: Error?
    private(set) var isOverLimit = false
    private(set) var isDiscarded = false
    private var handle: FileHandle?
    private var limit: Int64 = 0

    func begin(file: URL?, limit: Int64) throws {
        (response, size, error, writeError, isOverLimit, isDiscarded) = (nil, 0, nil, nil, false, false)
        self.limit = limit
        handle = nil
        guard let file else { return }
        try Data().write(to: file)
        handle = try FileHandle(forWritingTo: file)
    }

    func close() {
        do { try handle?.close() } catch { writeError = writeError ?? error }
        handle = nil
    }

    private var isStored: Bool { handle != nil && (200..<300).contains(response?.statusCode ?? 0) }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    /// Certificates are checked by the system; a password is never offered.
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let isCertificate = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(isCertificate ? .performDefaultHandling : .rejectProtectionSpace, nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        self.response = response as? HTTPURLResponse
        isOverLimit = isStored && response.expectedContentLength > limit
        completionHandler(isOverLimit ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !isOverLimit, !isDiscarded, writeError == nil else { return }
        size += Int64(data.count)
        if isStored {
            isOverLimit = size > limit
            if !isOverLimit { do { try handle?.write(contentsOf: data) } catch { writeError = error } }
        } else {
            isDiscarded = size > 1 << 20
        }
        if isOverLimit || isDiscarded || writeError != nil { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        self.error = error
        finished.signal()
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) { ended.signal() }
}
