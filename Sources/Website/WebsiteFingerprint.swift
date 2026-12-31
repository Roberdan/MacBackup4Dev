import CryptoKit
import Foundation

enum WebsiteHash {
    static func hex(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    /// Streams: a single file of a site may be 200 MB.
    static func hex(fileAt path: String) throws -> String {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        var digest = SHA256()
        while try autoreleasepool(invoking: {
            guard let block = try handle.read(upToCount: 1 << 20), !block.isEmpty else { return false }
            digest.update(data: block)
            return true
        }) {}
        return hex(digest.finalize())
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Decides whether a page changed, ignoring values a server regenerates at every request.
///
/// Each pattern's first group is the volatile part; only that part is ignored. A pattern that
/// is too wide would hide a real change, so the standard list holds only one-time security values;
/// an adapter adds what it knows about its platform (render times, cache-busters).
struct WebsiteFingerprint {
    static let standardPatterns = [
        #"\bnonce=["']([^"']*)["']"#,
        #""(?:crumb|nonce|csrf|csrfToken|csrf_token|authenticity_token)"\s*:\s*"([^"]*)""#,
        #"<(?:meta|input)\b[^>]*\bname=["'](?:crumb|csrf|csrf-token|csrf_token|_csrf|authenticity_token)["'][^>]*\b(?:content|value)=["']([^"']*)["']"#,
    ]
    static let standard = try! WebsiteFingerprint()

    private let expressions: [NSRegularExpression]

    init(adding patterns: [String] = []) throws {
        expressions = try (Self.standardPatterns + patterns).map {
            let expression = try NSRegularExpression(pattern: $0, options: [.caseInsensitive])
            guard expression.numberOfCaptureGroups >= 1 else { throw WebsiteArchiveError.invalidPattern($0) }
            return expression
        }
    }

    /// Only raw server answers carry volatile values; every other file is compared exactly.
    func value(_ data: Data, path: String) -> String {
        guard path.hasSuffix("/raw.html.txt") || path.hasSuffix("/raw.json.txt"),
              // Latin-1 maps every byte to one character: broken UTF-8 is compared too, nothing is lost.
              let text = NSMutableString(data: data, encoding: String.Encoding.isoLatin1.rawValue) else {
            return WebsiteHash.hex(data)
        }
        for expression in expressions {
            let matches = expression.matches(in: text as String, range: NSRange(location: 0, length: text.length))
            for match in matches.reversed() where match.range(at: 1).location != NSNotFound {
                text.replaceCharacters(in: match.range(at: 1), with: "")
            }
        }
        return WebsiteHash.hex(Data((text as String).utf8))
    }
}
