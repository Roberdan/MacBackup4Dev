import Foundation

/// robots.txt as RFC 9309 reads it: the group of our own name if there is one, otherwise `*`; the
/// longest matching rule wins, and `Allow` wins a tie.
struct WebsiteRobots {
    private struct Rule { let pattern: [UInt8]; let allows: Bool }

    private var rules: [Rule] = []
    private(set) var crawlDelay: TimeInterval = 0
    private(set) var sitemaps: [String] = []

    /// No file, no rule.
    init() {}

    init(_ data: Data) {
        let token = AppIdentity.name.lowercased()
        var agents: Set<String> = []
        var isReadingAgents = false
        var groups: [String: (rules: [Rule], delay: TimeInterval)] = [:]
        // 500 KiB is what the standard asks to read; the rest of a hostile file is ignored.
        for line in String(decoding: data.prefix(500 << 10), as: UTF8.self).split(whereSeparator: \.isNewline) {
            let content = line.prefix { $0 != "#" }
            guard let colon = content.firstIndex(of: ":") else { continue }
            let key = content[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = content[content.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t\u{FEFF}"))
            if key == "sitemap" { sitemaps.append(value); continue }
            if key == "user-agent" || key == "\u{FEFF}user-agent" {
                if !isReadingAgents { agents = [] }
                isReadingAgents = true
                // "Name/1.0" is written by many and means "Name".
                let agent = String(value.lowercased().prefix { $0 != "/" && $0 != " " })
                agents.insert(agent)
                if groups[agent] == nil { groups[agent] = ([], 0) }
                continue
            }
            isReadingAgents = false
            for agent in agents {
                switch key {
                case "allow", "disallow":
                    guard !value.isEmpty else { continue }
                    groups[agent]?.rules.append(Rule(pattern: Array(WebsiteURL.encode(Substring(value)).utf8), allows: key == "allow"))
                case "crawl-delay":
                    // An hour at most: beyond it is a mistake, or a trap.
                    if let delay = Double(value), delay > 0 { groups[agent]?.delay = min(delay, 3600) }
                default: break
                }
            }
        }
        let group = groups[token] ?? groups["*"]
        rules = group?.rules ?? []
        crawlDelay = group?.delay ?? 0
    }

    func allows(_ url: WebsiteURL) -> Bool {
        guard url.path != "/robots.txt" else { return true }
        let target = Array(url.pathAndQuery.utf8)
        let matching = rules.filter { Self.matches($0.pattern, target) }
        guard let longest = matching.map(\.pattern.count).max() else { return true }
        return matching.contains { $0.pattern.count == longest && $0.allows }
    }

    /// `*` is any text, a final `$` is the end. Goes back only to the last star: a pattern full
    /// of stars cannot make it slow.
    private static func matches(_ rule: [UInt8], _ text: [UInt8]) -> Bool {
        let star = UInt8(ascii: "*")
        let isAnchored = rule.last == UInt8(ascii: "$")
        let pattern = isAnchored ? Array(rule.dropLast()) : rule + [star]
        var p = 0, t = 0
        var lastStar: (p: Int, t: Int)?
        while t < text.count {
            if p < pattern.count, pattern[p] == star {
                lastStar = (p, t)
                p += 1
            } else if p < pattern.count, pattern[p] == text[t] {
                p += 1
                t += 1
            } else if let last = lastStar {
                p = last.p + 1
                t = last.t + 1
                lastStar = (last.p, t)
            } else { return false }
        }
        return pattern[p...].allSatisfy { $0 == star }
    }
}

/// How long a server that says "too many requests" wants to be left alone.
enum WebsiteBackoff {
    static let maxInARow = 5

    /// Its own answer (seconds or a date), otherwise one minute, doubling up to 15.
    static func wait(retryAfter: String?, inARow count: Int, now: Date) -> TimeInterval {
        if let text = retryAfter?.trimmingCharacters(in: .whitespaces) {
            if let seconds = Double(text), seconds >= 0, seconds.isFinite { return max(1, seconds) }
            if let date = httpDate(text) { return max(1, date.timeIntervalSince(now)) }
        }
        return min(60 * pow(2, Double(max(1, count) - 1)), 15 * 60)
    }

    private static func httpDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        for format in ["EEE, dd MMM yyyy HH:mm:ss 'GMT'", "EEEE, dd-MMM-yy HH:mm:ss 'GMT'", "EEE MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }
}
