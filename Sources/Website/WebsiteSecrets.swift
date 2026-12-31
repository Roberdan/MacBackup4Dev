import Foundation

/// Finds passwords, tokens and keys in a text or a JSON document and takes them out. A value found stays
/// in memory, to look for it in the other files too: it is never in a finding, an error or a log.
///
/// It prefers one redaction too many: a value taken out by mistake is listed, a secret left in is not.
struct WebsiteSecrets {
    enum Kind: String, Codable, CaseIterable {
        case privateKey, bearer, basicAuth, urlPassword, webhook, providerKey, password, token, random, personal

        var title: String {
            switch self {
            case .privateKey: return "chiave privata"
            case .bearer: return "autorizzazione Bearer"
            case .basicAuth: return "autorizzazione con nome e password"
            case .urlPassword: return "password in un indirizzo"
            case .webhook: return "indirizzo webhook"
            case .providerKey: return "chiave di un servizio"
            case .password: return "password"
            case .token: return "token o chiave"
            case .random: return "valore casuale in un campo per chiavi"
            case .personal: return "dato personale di un visitatore"
            }
        }
        var marker: String { "[REDACTED:\(rawValue)]" }
    }

    struct Finding: Codable, Equatable { var field: String; var kind: Kind }

    /// What was taken out, to be searched everywhere else. Only values that cannot be ordinary words.
    private(set) var values: [String: Kind] = [:]

    // MARK: - Text

    private struct Hit { var range: NSRange; var kind: Kind; var key: String? }

    /// `isProse`: notes written by a person, where "Password: due parole" ends at the end of the line.
    mutating func redact(_ text: String, isProse: Bool) -> (text: String, findings: [Finding]) {
        let source = text as NSString
        var hits = Self.fixed.flatMap { $0.hits(in: source) } + Self.keyed.flatMap { $0.hits(in: source) }
        if isProse { hits += Self.prose.flatMap { $0.hits(in: source) } }
        guard !hits.isEmpty else { return (text, []) }
        hits.sort { ($0.range.location, -$0.range.length) < ($1.range.location, -$1.range.length) }
        var merged: [Hit] = []
        for hit in hits {
            // Recorded one by one: the same secret may appear elsewhere without what surrounds it here.
            remember(source.substring(with: hit.range), hit.kind)
            if let last = merged.last, hit.range.location < NSMaxRange(last.range) {
                merged[merged.count - 1].range = NSUnionRange(last.range, hit.range)
                merged[merged.count - 1].key = last.key ?? hit.key
            } else { merged.append(hit) }
        }
        var result = "", findings: [Finding] = [], end = 0, line = 1
        for hit in merged {
            let before = source.substring(with: NSRange(location: end, length: hit.range.location - end))
            line += Self.lines(before)
            findings.append(.init(field: "riga \(line)" + (hit.key.map { " (\($0))" } ?? ""), kind: hit.kind))
            line += Self.lines(source.substring(with: hit.range))
            result += before + hit.kind.marker
            end = NSMaxRange(hit.range)
        }
        return (result + source.substring(from: end), findings)
    }

    private static func lines(_ text: String) -> Int { text.utf8.reduce(0) { $0 + ($1 == 10 ? 1 : 0) } }

    private mutating func remember(_ value: String, _ kind: Kind) {
        guard kind != .personal, value.utf16.count >= 8, value.contains(where: { !$0.isLetter && !$0.isWhitespace }) else { return }
        values[value] = kind
        // The same value as it is written inside a JSON file.
        if let data = try? WebsiteJSON.encode([value]), let list = String(data: data, encoding: .utf8),
           let start = list.firstIndex(of: "\""), let end = list.lastIndex(of: "\""), start < end {
            values[String(list[list.index(after: start)..<end])] = kind
        }
    }

    /// Takes out the values found anywhere, where nothing around them says what they are.
    func sweep(_ text: String) -> (text: String, findings: [Finding]) {
        var text = text, findings: [Finding] = []
        for (value, kind) in values.sorted(by: { ($0.key.utf16.count, $0.key) > ($1.key.utf16.count, $1.key) }) {
            var start = text.startIndex
            while let found = text.range(of: value, options: .literal, range: start..<text.endIndex) {
                findings.append(.init(field: "riga \(1 + Self.lines(String(text[..<found.lowerBound])))", kind: kind))
                let offset = text.utf16.distance(from: text.startIndex, to: found.lowerBound) + kind.marker.utf16.count
                text.replaceSubrange(found, with: kind.marker)
                start = text.utf16.index(text.startIndex, offsetBy: offset)
            }
        }
        return (text, findings)
    }

    // MARK: - JSON

    /// Works on the values, so an escaped character cannot hide one.
    mutating func redact(_ json: WebsiteJSONValue, path: String = "", key: String? = nil) -> (json: WebsiteJSONValue, findings: [Finding]) {
        switch json {
        case .string(let text):
            if let key, let kind = Self.classify(key: key, value: text) {
                remember(text, kind)
                return (.string(kind.marker), [.init(field: path, kind: kind)])
            }
            let isCode = text.contains { "<;{".contains($0) }
            let (clean, findings) = redact(text, isProse: !isCode)
            return (.string(clean), findings.map { .init(field: "\(path), \($0.field)", kind: $0.kind) })
        case .int, .number:
            guard let key, Self.isPassword(Self.words(key)), !Self.isAbout(Self.words(key)) else { return (json, []) }
            if case .int(let number) = json { remember(String(number), .password) }
            return (.string(Kind.password.marker), [.init(field: path, kind: .password)])
        case .array(let list):
            var findings: [Finding] = []
            let clean = list.enumerated().map { index, item in
                let (value, found) = redact(item, path: "\(path)[\(index)]", key: key)
                findings += found
                return value
            }
            return (.array(clean), findings)
        case .object(let object):
            // {"name": "API_KEY", "value": "…"}: the name of the value is beside it.
            func isKeyLike(_ text: String) -> Bool { Self.isKeyLike(Self.words(text)) }
            let names: [String] = ["name", "key", "label", "field", "id"].compactMap { object[$0]?.string }
            let label: String? = names.first(where: isKeyLike) ?? key.flatMap { isKeyLike($0) ? $0 : nil }
            var clean: [String: WebsiteJSONValue] = [:], findings: [Finding] = []
            for name in object.keys.sorted() {
                let (safe, inName) = redact(name, isProse: false)
                let at = path.isEmpty ? safe : "\(path).\(safe)"
                let holder = ["value", "content", "default", "current", "data"].contains(name.lowercased()) ? label ?? name : name
                let (value, found) = redact(object[name]!, path: at, key: holder)
                clean[safe] = value
                findings += inName.map { .init(field: at, kind: $0.kind) } + found
            }
            return (.object(clean), findings)
        case .null, .bool: return (json, [])
        }
    }

    // MARK: - Names of fields

    /// `smtpPassword`, `SMTP_PASSWORD` and `smtp-password` are the same words.
    static func words(_ name: String) -> [String] {
        var words: [String] = [], word = "", wasLower = false
        for character in name {
            guard character.isLetter || character.isNumber else {
                if !word.isEmpty { words.append(word); word = "" }
                wasLower = false
                continue
            }
            if character.isUppercase, wasLower { words.append(word); word = "" }
            word += character.lowercased()
            wasLower = !character.isUppercase
        }
        if !word.isEmpty { words.append(word) }
        return words
    }

    private static let passwordWords: Set<String> = ["password", "passwords", "passwd", "pwd", "pass", "passphrase", "passcode", "psw"]
    private static let secretWords: Set<String> = ["secret", "secrets", "credential", "credentials", "segreto", "segreta", "credenziali", "apikey"]
    private static let secretNames = ["password", "passwd", "passphrase", "apikey", "accesskey", "secretkey", "privatekey", "authkey", "authtoken",
                                      "accesstoken", "refreshtoken", "bearertoken", "clientsecret", "appsecret", "sharedsecret", "signingsecret",
                                      "accountkey", "chiaveapi", "chiaveprivata", "chiavesegreta", "tokendiaccesso"]
    private static let keyWords: Set<String> = ["key", "keys", "token", "tokens", "auth", "authorization", "signature", "sig", "sid", "webhook",
                                                "license", "licence", "bearer", "seed", "salt", "nonce", "jwt", "session", "chiave", "licenza"]
    /// `passwordHint`, `passwordProtected`: they talk about a secret, they do not hold it.
    private static let aboutWords: Set<String> = ["label", "hint", "placeholder", "protected", "required", "field", "enabled", "text", "message",
                                                  "title", "type", "length", "name", "page", "description", "ref", "color", "size", "visible"]

    private static func isPassword(_ words: [String]) -> Bool {
        !passwordWords.isDisjoint(with: words) || ["password", "passwd", "passphrase"].contains { words.joined().contains($0) }
    }
    private static func isSecret(_ words: [String]) -> Bool {
        let joined = words.joined()
        return !secretWords.isDisjoint(with: words) || secretNames.contains { joined.contains($0) }
    }
    private static func isAbout(_ words: [String]) -> Bool { words.last.map(aboutWords.contains) ?? true }
    private static func isKeyLike(_ words: [String]) -> Bool {
        !isAbout(words) && (isPassword(words) || isSecret(words) || !keyWords.isDisjoint(with: words))
    }

    /// Whether a value in quotes, in a field with this name, is a secret.
    static func classify(key: String, value: String) -> Kind? {
        let words = words(key), value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isKeyLike(words), !isPlaceholder(value) else { return nil }
        if isPassword(words) { return .password }
        if words.contains("webhook"), value.contains("://") { return .webhook }
        if words.contains("authorization"), let scheme = value.split(separator: " ").first?.lowercased(), value.contains(" "),
           ["basic", "bearer", "digest", "token", "apikey"].contains(scheme) { return scheme == "basic" ? .basicAuth : .bearer }
        guard !value.contains(where: \.isWhitespace) else { return words.contains(where: secretWords.contains) ? .token : nil }
        if isSecret(words), value.count >= 6 { return .token }
        if words.contains("token"), value.count >= 8, value.contains(where: \.isNumber) { return .token }
        return looksRandom(value) ? .random : nil
    }

    private static func isPlaceholder(_ value: String) -> Bool {
        value.isEmpty || value.hasPrefix("[REDACTED") || (value.hasPrefix("<") && value.hasSuffix(">")) || value.hasPrefix("{{") || value.hasPrefix("${")
            || ["null", "nil", "none", "true", "false", "undefined", "n/a", "nessuna", "nessuno"].contains(value.lowercased())
            || value.allSatisfy { "*•·xX.-_ ".contains($0) }
    }

    /// Long, without spaces, and not made of words, numbers or dates joined by a dash.
    static func looksRandom(_ value: String) -> Bool {
        guard (16...4096).contains(value.utf8.count),
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || "+/=_-.:~".utf8.contains($0) })
        else { return false }
        let parts = value.split { !$0.isLetter && !$0.isNumber }
        let isWords = parts.allSatisfy { part in
            part.allSatisfy(\.isNumber) || part.count < 20 && (part.dropFirst().allSatisfy(\.isLowercase) || part.allSatisfy(\.isUppercase))
        }
        guard !isWords, entropy(value) >= 3 else { return false }
        if value.contains(where: \.isNumber), value.contains(where: \.isLetter) { return true }
        let letters = Array(value)
        return zip(letters, letters.dropFirst()).filter { $0.isUppercase != $1.isUppercase }.count * 3 > letters.count
    }

    /// Bits per character.
    static func entropy(_ value: String) -> Double {
        let counts = Dictionary(grouping: value.utf8, by: { $0 }).values.map { Double($0.count) / Double(value.utf8.count) }
        return -counts.reduce(0) { $0 + $1 * log2($1) }
    }

    // MARK: - Rules

    private struct Rule {
        let expression: NSRegularExpression
        /// The group that holds the name, if any, and those that may hold the value.
        var key: Int?
        var groups = [1]
        /// Nil: not a secret. `range` may be made smaller.
        let judge: (_ key: String, _ value: String) -> Kind?

        init(_ pattern: String, key: Int? = nil, groups: [Int] = [1], _ judge: @escaping (String, String) -> Kind?) {
            expression = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            (self.key, self.groups, self.judge) = (key, groups, judge)
        }

        init(exact pattern: String, group: Int = 0, _ kind: Kind) {
            expression = try! NSRegularExpression(pattern: pattern)
            (groups, judge) = ([group], { _, value in WebsiteSecrets.isPlaceholder(value) ? nil : kind })
        }

        func hits(in text: NSString) -> [Hit] {
            expression.matches(in: text as String, range: NSRange(location: 0, length: text.length)).compactMap { match in
                guard var range = groups.map(match.range(at:)).first(where: { $0.location != NSNotFound }), range.length > 0 else { return nil }
                let name = key.map { text.substring(with: match.range(at: $0)) }
                var value = text.substring(with: range)
                // Spaces and Markdown around a value are not part of it.
                let start = value.prefix { " \t*_`".contains($0) }.utf16.count
                value = String(value.dropFirst(start))
                while let last = value.last, " \t\r*`".contains(last) { value.removeLast() }
                range = NSRange(location: range.location + start, length: value.utf16.count)
                guard range.length > 0, let kind = judge(name ?? "", value) else { return nil }
                return Hit(range: range, kind: kind, key: name.map { String($0.prefix(80)) })
            }
        }
    }

    // Every length has a limit: a page on one line, or made on purpose, must not take hours.
    private static let quote = #"(\\*["'`]|&quot;|&#39;|&#34;)"#
    private static let name = #"(?<![\w$.-])([A-Za-z_$][\w.$-]{0,80})"#

    /// Recognised by their own shape.
    private static let fixed: [Rule] = [
        // The second half is for a key cut short: its lines, not the text after it.
        Rule(exact: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----(?:[\s\S]{0,20000}?-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----|(?:\s{0,4}[\w-]{1,40}: [^\n]{0,200}){0,5}(?:(?:\s|\\[nr])*[A-Za-z0-9+/=]{20,})*(?:(?:\s|\\[nr])[A-Za-z0-9+/=]+(?=\\|\s*\n|\s*$|["'<]))?)"#, .privateKey),
        Rule(#"\bauthorization(?:\\*["'`]|&quot;)?\s*[:=,]\s*(?:\\*["'`]|&quot;)?(basic|bearer|digest|token|apikey)\s+([^"'`<>\s,&\\]+)"#, key: 1, groups: [2]) { key, value in
            isPlaceholder(value) ? nil : key.lowercased() == "basic" ? .basicAuth : .bearer
        },
        Rule(#"\bbearer\s+([A-Za-z0-9._~+/=-]{8,})"#) { _, value in value.contains(where: \.isNumber) ? .bearer : nil },
        // "basic information" is not a password.
        Rule(#"\bbasic\s+([A-Za-z0-9+/]{8,}={0,2})"#) { _, value in
            Data(base64Encoded: value).flatMap { String(data: $0, encoding: .utf8) }?.contains(":") == true ? .basicAuth : nil
        },
        Rule(#"\b[a-z][a-z0-9+.-]{0,20}://[^\s/:@"'<>]{0,200}:([^\s/@"'<>]{1,500})@"#) { _, value in isPlaceholder(value) ? nil : .urlPassword },
        Rule(#"\bhttps?:\\?/\\?/(?:hooks\.slack\.com|(?:[\w-]+\.)?discord(?:app)?\.com\\?/api\\?/webhooks|[\w.-]*webhook\.office\.com|outlook\.office(?:365)?\.com\\?/webhook|hooks\.zapier\.com|hooks?\.[\w-]+\.make\.com|hook\.integromat\.com|maker\.ifttt\.com|api\.telegram\.org|chat\.googleapis\.com|script\.google\.com\\?/macros|[\w.-]+\.logic\.azure\.com(?::\d+)?)\\?/([^\s"'`<>]+)"#) { _, value in
            value.hasPrefix("[REDACTED") ? nil : .webhook
        },
        // Any other address that calls itself a webhook and carries something long.
        Rule(#"\bhttps?:\\?/\\?/[^\s"'`<>]{0,200}?(?:webhooks?|hooks)\\?/([^\s"'`<>]{12,500})"#) { _, value in
            value.split(separator: "/").contains { looksRandom(String($0)) } ? .webhook : nil
        },
        Rule(exact: #"\b(?:AKIA|ASIA|AGPA|AIDA|AROA)[0-9A-Z]{16}\b"#, .providerKey),
        Rule(exact: #"\b(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,}|glpat-[\w-]{20,})"#, .providerKey),
        Rule(exact: #"\b(?:xox[abeprs]|xapp)-[A-Za-z0-9-]{10,}"#, .providerKey),
        Rule(exact: #"\b(?:(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{10,}|whsec_[A-Za-z0-9+/=]{16,})"#, .providerKey),
        Rule(exact: #"\bAIza[0-9A-Za-z_-]{35}|\bGOCSPX-[\w-]{20,}|\bya29\.[\w.-]{20,}"#, .providerKey),
        Rule(exact: #"\bSG\.[\w-]{16,}\.[\w-]{16,}|\bkey-[0-9a-zA-Z]{32}\b|\b[0-9a-f]{32}-us\d{1,2}\b"#, .providerKey),
        Rule(exact: #"\b(?:SK|AC)[0-9a-f]{32}\b|\bsk-[A-Za-z0-9_-]{20,}|\bpat-(?:na|eu)\d-[0-9a-f-]{36}"#, .providerKey),
        Rule(exact: #"\bshp(?:at|ca|pa|ss)_[a-fA-F0-9]{32}|\bnpm_[A-Za-z0-9]{36}|\bhf_[A-Za-z0-9]{30,}|\bdo[opr]_v1_[a-f0-9]{64}|\bsq0(?:atp|csp)-[\w-]{20,}"#, .providerKey),
        Rule(exact: #"\bEAA[A-Za-z0-9]{40,}|\b\d{8,10}:[A-Za-z0-9_-]{35}\b|\baccess_token\$[\w$]{20,}"#, .providerKey),
        Rule(exact: #"\beyJ[\w-]{10,4000}\.[\w-]{10,8000}\.[\w-]{0,4000}"#, .token),
        Rule(exact: #"(?:AccountKey|SharedAccessKey|SharedAccessSignature)=([^;"'\s<>]{8,})"#, group: 1, .token),
        // What a WordPress-style export says about who left a comment.
        Rule(#"<wp:(?:comment_author_email|comment_author_IP|author_email)>\s*(?:<!\[CDATA\[)?([^<\]]+)"#) { _, value in
            isPlaceholder(value) ? nil : .personal
        },
    ]

    /// Recognised by the name of the field. Each match ends at the opening quote and the value is only
    /// looked at: a field inside the value of another one is still found.
    private static let keyed: [Rule] = [
        Rule(name + #"(?:\\*["'`]|&quot;|&#39;|&#34;)?\]?\s*[:=]\s*"# + quote + #"(?=((?:\\.|(?!\2).){1,4000}?)\2)"#, key: 1, groups: [3], classify),
        Rule(name + #"(?:\\*["'`]|&quot;|&#39;|&#34;)?\]?\s*[:=]\s*(?=([^\s"'`<>,;&(){}\[\]|\\=]{1,4000})(?![\w(]))"#, key: 1, groups: [2]) { key, value in
            // Without quotes it may be code: `password = field.value`.
            guard value.contains(where: \.isNumber), let kind = classify(key: key, value: value) else { return nil }
            return kind == .password || looksRandom(value) ? kind : nil
        },
        Rule(#"(?:[?&]|&amp;|&#38;|\\u0026)([\w.\[\]-]{1,80})=(?=([^&\s"'`<>#\\]{1,4000}))"#, key: 1, groups: [2], classify),
        Rule(#"<([A-Za-z_][\w:.-]{0,80})(?:\s[^<>]*)?>(?=\s*(?:<!\[CDATA\[(.{1,4000}?)\]\]>|([^<]{1,4000}))\s*</\1>)"#, key: 1, groups: [2, 3], classify),
        Rule(#"<wp:meta_key>\s*(?:<!\[CDATA\[)?([^<\]]{1,80})(?:\]\]>)?\s*</wp:meta_key>\s*<wp:meta_value>\s*(?=(?:<!\[CDATA\[(.{1,4000}?)\]\]>|([^<]{1,4000})))"#,
             key: 1, groups: [2, 3], classify),
        Rule(#"\bname\s*=\s*["']([^"'<>]{1,80})["'][^<>]{0,300}?\b(?:value|content)\s*=\s*(["'])(?=((?:(?!\2).){1,4000}?)\2)"#, key: 1, groups: [3], classify),
        Rule(#"\b(?:value|content)\s*=\s*(["'])((?:(?!\1).){1,4000}?)\1[^<>]{0,300}?\bname\s*=\s*["']([^"'<>]{1,80})["']"#, key: 3, groups: [2], classify),
        // setRequestHeader("X-Api-Key", "…") and the serialized settings of an export: s:8:"password";s:7:"…".
        Rule(#"(?:\(\s*|s:\d+:)"# + quote + #"([\w.$ -]{1,80})\1\s*[,;]\s*(?:s:\d+:)?"# + quote + #"(?=((?:\\.|(?!\3).){1,4000}?)\3)"#, key: 2, groups: [4], classify),
    ]

    /// The name may be more than one word ("API key"). A password ends with the line, a key at the first space.
    private static let proseName = #"(?<![\w.-])((?:[\p{L}_][\w.-]{0,40}[ \t]{1,4}){0,2}[\p{L}_][\w.-]{0,80})[*_`"]{0,4}[ \t]{0,20}[:=|][ \t]{0,20}[*_`"]{0,4}[ \t]{0,20}"#
    private static let prose: [Rule] = [
        Rule(proseName + #"(?=([^\n|]{1,1000}))"#, key: 1, groups: [2]) { classify(key: $0, value: $1) == .password ? .password : nil },
        Rule(proseName + #"(?=([^\s|]{1,4000}))"#, key: 1, groups: [2], classify),
        Rule(#"\b(password|passphrase|pwd)\s+(?:è|e'|is)\s*:?\s+(\S+)"#, key: 1, groups: [2]) { _, value in
            value.contains(where: \.isNumber) ? .password : nil
        },
    ]
}
