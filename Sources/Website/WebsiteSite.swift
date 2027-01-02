import Foundation

/// One `[website.<name>]` section exactly as written. It is kept even when invalid: saving the
/// settings must never delete a line the user mistyped. `site()` says whether it can be used.
struct WebsiteConfig: Equatable {
    var name: String
    var url = ""
    /// Requests per second.
    var rate = 1.0
    var schedule = WebsiteSchedule.weekly.rawValue
    var enabled = true
    var robots = WebsiteRobotsPolicy.respect.rawValue

    func site() throws -> WebsiteSite { try WebsiteSite(self) }
}

enum WebsiteSchedule: String { case manual, daily, weekly, monthly }

/// `ownerOverride`: the user declares to own the site, so the `Disallow` rules of its own host are not
/// applied. Nothing else changes: pace, `Crawl-delay`, waits, reserved paths, every other host.
enum WebsiteRobotsPolicy: String, Codable { case respect, ownerOverride = "owner-override" }

enum WebsiteSiteError: LocalizedError, Equatable {
    case invalidName(String), invalidURL(String), notHTTPS(String), invalidRate(Double), invalidSchedule(String)
    case invalidRobots(String)
    case duplicate(String, String)

    var errorDescription: String? {
        switch self {
        case .invalidName(let name):
            return "Nome del sito non valido: «\(name)» (solo lettere senza accenti, numeri, - e _, massimo 64)"
        case .invalidURL(let url): return "Indirizzo del sito non valido: «\(url)»"
        case .notHTTPS(let url): return "L'indirizzo deve iniziare con https://: «\(url)»"
        case .invalidRate(let rate):
            return "Velocità non valida: \(rate) (più di 0 e al massimo \(WebsiteSite.maxRate) richieste al secondo)"
        case .invalidSchedule(let value): return "Frequenza non valida: «\(value)» (manual, daily, weekly, monthly)"
        case .invalidRobots(let value): return "Regola per robots.txt non valida: «\(value)» (respect, owner-override)"
        case .duplicate(let name, let other): return "«\(name)» è lo stesso sito di «\(other)»"
        }
    }
}

/// A website that passed every check.
struct WebsiteSite: Equatable {
    /// A faster crawl of a real site caused 429s and got in its owner's way: no setting goes beyond this.
    static let maxRate = 2.0

    let name: String
    let url: URL
    let rate: Double
    let schedule: WebsiteSchedule
    let enabled: Bool
    let robots: WebsiteRobotsPolicy
    /// The archive folder. From the address, not the name: renaming a site keeps its history.
    let siteID: String

    init(_ config: WebsiteConfig) throws {
        guard Self.isValidName(config.name) else { throw WebsiteSiteError.invalidName(config.name) }
        guard let address = WebsiteURL(config.url), !address.hasQuery, !config.url.contains("#"),
              let url = URL(string: address.absolute) else { throw WebsiteSiteError.invalidURL(config.url) }
        guard address.absolute.hasPrefix("https://") else { throw WebsiteSiteError.notHTTPS(config.url) }
        guard config.rate > 0, config.rate <= Self.maxRate else { throw WebsiteSiteError.invalidRate(config.rate) }
        guard let schedule = WebsiteSchedule(rawValue: config.schedule) else {
            throw WebsiteSiteError.invalidSchedule(config.schedule)
        }
        guard let robots = WebsiteRobotsPolicy(rawValue: config.robots) else { throw WebsiteSiteError.invalidRobots(config.robots) }
        name = config.name
        self.url = url
        rate = config.rate
        self.schedule = schedule
        enabled = config.enabled
        self.robots = robots
        siteID = address.id
    }

    /// Safe as a config section, a command argument and a file name.
    static func isValidName(_ name: String) -> Bool {
        func isAlphanumeric(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }
        guard let first = name.utf8.first, isAlphanumeric(first), name.utf8.count <= 64 else { return false }
        return name.utf8.allSatisfy { isAlphanumeric($0) || $0 == 45 || $0 == 95 }
    }
}

extension Config {
    /// Usable sites, and why the others are not. Two names for one address would share an archive.
    func websiteSites() -> (sites: [WebsiteSite], problems: [WebsiteSiteError]) {
        var sites: [WebsiteSite] = []
        var problems: [WebsiteSiteError] = []
        for website in websites {
            do {
                let site = try website.site()
                if let other = sites.first(where: { $0.siteID == site.siteID }) {
                    throw WebsiteSiteError.duplicate(site.name, other.name)
                }
                sites.append(site)
            } catch let error as WebsiteSiteError { problems.append(error) }
            catch { problems.append(.invalidURL(website.url)) }
        }
        return (sites, problems)
    }
}

/// A web address in one canonical spelling. `absolute` can be requested; `identity` names the
/// page: it also ignores http/https, `www.` and one final slash, which lead to the same page.
///
/// Case and the Unicode form of the path stay significant: a server may serve different pages.
/// Everything is percent-encoded ASCII, because Swift compares "é" and "e + accent" as equal and
/// a dictionary would silently merge the two. URLComponents is not used for the path: it encodes
/// again the `%20` of an address that also contains a raw accent.
struct WebsiteURL: Hashable {
    let absolute: String
    let identity: String
    let hasQuery: Bool

    /// Name of the page folder (and, for a site address, of its archive).
    var id: String { String(WebsiteHash.hex(Data(identity.utf8)).prefix(32)) }

    init?(_ text: String) {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if let fragment = rest.firstIndex(of: "#") { rest = rest[..<fragment] }
        guard let separator = rest.range(of: "://") else { return nil }
        let scheme = rest[..<separator.lowerBound].lowercased()
        guard scheme == "https" || scheme == "http" else { return nil }
        rest = rest[separator.upperBound...]
        let end = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
        // "@" would be a user name or a password.
        guard !rest[..<end].contains("@"),
              let authority = URLComponents(string: "https://" + rest[..<end]),
              var host = authority.encodedHost?.lowercased() else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return nil }
        let port = authority.port.flatMap { $0 == 443 && scheme == "https" || $0 == 80 && scheme == "http" ? nil : ":\($0)" } ?? ""

        let tail = rest[end...]
        let question = tail.firstIndex(of: "?")
        var path = Self.resolvingDots(Self.encode(tail[..<(question ?? tail.endIndex)]))
        let query = question.map { Self.encode(tail[tail.index(after: $0)...]) } ?? ""
        hasQuery = !query.isEmpty
        let suffix = query.isEmpty ? "" : "?" + query
        absolute = "\(scheme)://\(host)\(port)\(path)\(suffix)"

        if host.hasPrefix("www."), host.dropFirst(4).contains(".") { host.removeFirst(4) }
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        identity = "https://\(host)\(port)\(path)\(suffix)"
    }

    private static let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)
    private static let allowed = unreserved.union("!$&'()*+,;=:@/?".utf8)

    /// One spelling per byte: `%7e`, `%7E` and `~` are the same, `%2F` stays distinct from `/`.
    static func encode(_ text: Substring) -> String {
        let bytes = Array(text.utf8)
        var out = ""
        var index = 0
        while index < bytes.count {
            var byte = bytes[index]
            var escaped = false
            if byte == 0x25, index + 2 < bytes.count,
               let high = Character(UnicodeScalar(bytes[index + 1])).hexDigitValue,
               let low = Character(UnicodeScalar(bytes[index + 2])).hexDigitValue {
                byte = UInt8(high * 16 + low)
                escaped = true
                index += 2
            }
            index += 1
            if (escaped ? unreserved : allowed).contains(byte) {
                out.unicodeScalars.append(UnicodeScalar(byte))
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    private static func resolvingDots(_ path: String) -> String {
        var kept: [Substring] = []
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        for (offset, part) in parts.enumerated() {
            let isLast = offset == parts.count - 1
            switch part {
            case ".": if isLast { kept.append("") }
            case "..":
                _ = kept.popLast()
                if isLast { kept.append("") }
            default: kept.append(part)
            }
        }
        return "/" + kept.joined(separator: "/")
    }
}

extension WebsiteURL {
    private var parts: (authority: Substring, rest: Substring) {
        let start = absolute.range(of: "://")!.upperBound
        let end = absolute[start...].firstIndex(of: "/")!
        return (absolute[start..<end], absolute[end...])
    }

    /// The host, with the port when it is not the usual one.
    var authority: String { String(parts.authority) }
    var host: String { String(authority.prefix { $0 != ":" }) }
    var pathAndQuery: String { String(parts.rest) }
    var path: String { String(parts.rest.prefix { $0 != "?" }) }

    /// The same address on https: nothing is ever asked in clear.
    var secured: WebsiteURL {
        absolute.hasPrefix("http://") ? WebsiteURL("https://" + absolute.dropFirst(7)) ?? self : self
    }

    /// An address as written in a page or in a redirect. Nil for `mailto:`, `javascript:`, `data:`…
    func resolve(_ reference: String) -> WebsiteURL? {
        var text = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        text.unicodeScalars.removeAll { $0 == "\n" || $0 == "\r" || $0 == "\t" }
        text = String(text.prefix { $0 != "#" })
        // Browsers read "\" as "/" before the query.
        let question = text.firstIndex(of: "?") ?? text.endIndex
        text = text[..<question].replacingOccurrences(of: "\\", with: "/") + text[question...]
        guard let first = text.first else { return self }
        if let colon = text.firstIndex(of: ":"), first.isASCII, first.isLetter,
           text[..<colon].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) }) {
            return WebsiteURL(text)
        }
        let scheme = absolute.prefix { $0 != ":" }
        if text.hasPrefix("//") { return WebsiteURL("\(scheme):\(text)") }
        let origin = "\(scheme)://\(authority)"
        if first == "/" { return WebsiteURL(origin + text) }
        if first == "?" { return WebsiteURL(origin + path + text) }
        return WebsiteURL(origin + path[...path.lastIndex(of: "/")!] + text)
    }
}
