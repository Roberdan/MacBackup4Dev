import CryptoKit
import Darwin
import Foundation

enum WebsiteCopyError: LocalizedError, Equatable {
    case noCopy, unreadable(String), changed

    var errorDescription: String? {
        switch self {
        case .noCopy: return "Nessuna copia di questo sito da leggere"
        case .unreadable(let file): return "La copia è rovinata: \(file) non è leggibile"
        case .changed: return "La copia del sito è stata sostituita proprio adesso: riprova"
        }
    }
}

/// A finished copy of a site, only to be read: the one on this Mac or the one inside a snapshot.
/// It contacts nobody.
struct WebsiteCopy {
    let folder: URL
    let manifest: WebsiteManifest
    let site: WebsiteURL
    let pages: [WebsitePage]
    let assets: [String: WebsiteAsset]
    private let byID: [String: WebsitePage]

    init(_ folder: URL) throws {
        guard WebsitePanel.isFolder(folder.path), let manifest = WebsiteManifest.read(from: folder) else { throw WebsiteCopyError.noCopy }
        guard let site = WebsiteURL(manifest.siteURL) else { throw WebsiteCopyError.unreadable(WebsiteLayout.manifest) }
        (self.folder, self.manifest, self.site) = (folder, manifest, site)
        func read<T: Decodable>(_ type: T.Type, _ path: String) throws -> T {
            guard let value = WebsiteJSON.read(type, folder.appendingPathComponent(path)) else { throw WebsiteCopyError.unreadable(path) }
            return value
        }
        pages = try read(WebsiteIndex.self, WebsiteLayout.index).pages.filter { WebsiteLayout.isHex($0.id, 32) }.sorted { ($0.url, $0.id) < ($1.url, $1.id) }
        assets = Dictionary(try read(WebsiteAssetList.self, WebsiteLayout.assets).assets.map { ($0.sha256, $0) }, uniquingKeysWith: { first, _ in first })
        byID = Dictionary(pages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    subscript(_ id: String) -> WebsitePage? { byID[id] }

    /// Another crawl took its place while it was being read.
    var isStillThere: Bool { WebsiteManifest.read(from: folder)?.generation == manifest.generation }

    func isOwn(_ url: WebsiteURL) -> Bool {
        func bare(_ url: WebsiteURL) -> Substring { url.authority.hasPrefix("www.") ? url.authority.dropFirst(4) : Substring(url.authority) }
        return bare(url) == bare(site)
    }

    /// The files of a page gone from the site are apart, with the day it went.
    func path(_ page: WebsitePage, _ file: String) -> String {
        page.status == .removed ? WebsiteLayout.removedPage(page.id, on: page.removedOn ?? "", file) : WebsiteLayout.page(page.id, file)
    }

    // MARK: - Files

    /// A name of the layout, and no link on the way: a copy found on a disk is not trusted.
    func file(_ path: String) throws -> URL {
        guard WebsiteLayout.isAllowed(path) else { throw WebsiteArchiveError.invalidPath(path) }
        var parent = folder.path
        for part in path.split(separator: "/").dropLast() {
            parent += "/" + part
            guard WebsitePanel.isFolder(parent) else { throw WebsiteArchiveError.missingFile(path) }
        }
        let full = folder.appendingPathComponent(path)
        guard WebsiteTree.regularFileSize(full.path) != nil else { throw WebsiteArchiveError.missingFile(path) }
        return full
    }

    /// Exactly the file that was saved: also how a copy mixing two crawls is recognised.
    func data(_ path: String, as listed: WebsiteManifest.File? = nil) throws -> Data {
        let data = try Data(contentsOf: file(path))
        guard let known = listed ?? manifest.files[path], WebsiteHash.hex(data) == known.sha256 else { throw WebsiteArchiveError.damagedAsset(path) }
        return data
    }

    func json<T: Decodable>(_ type: T.Type, _ path: String) throws -> T {
        do { return try JSONDecoder().decode(type, from: data(path)) } catch is DecodingError { throw WebsiteCopyError.unreadable(path) }
    }

    /// By reading and writing, never a clone. A file that is not what the list says is not left there.
    func copy(_ path: String, to target: URL, as listed: WebsiteManifest.File? = nil) throws {
        let input = open(try file(path).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw WebsiteArchiveError.system("open", errno) }
        let source = FileHandle(fileDescriptor: input, closeOnDealloc: true)
        defer { try? source.close() }
        let output = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw WebsiteArchiveError.system("open", errno) }
        let written = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        defer { try? written.close() }
        do {
            var digest = SHA256()
            while try autoreleasepool(invoking: {
                guard let block = try source.read(upToCount: 1 << 20), !block.isEmpty else { return false }
                digest.update(data: block)
                try written.write(contentsOf: block)
                return true
            }) {}
            let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
            guard hash == (listed ?? manifest.files[path])?.sha256 else { throw WebsiteArchiveError.damagedAsset(path) }
        } catch {
            unlink(target.path)
            throw error
        }
    }
}

extension WebsiteURL {
    /// The address without its host. Nil when a browser would read the path as another host.
    var localPath: String? { pathAndQuery.hasPrefix("//") ? nil : pathAndQuery }
}

/// Names a person can read, made from names a site chose: ASCII letters, digits, `-` and `_`, so there is
/// no way out of the folder and the same name on every disk. Two that come out equal get a number.
struct WebsiteReadableNames {
    private var taken: Set<String> = []

    static func safe(_ text: String, or fallback: String) -> String {
        let latin = text.precomposedStringWithCanonicalMapping.applyingTransform(StringTransform("Any-Latin; Latin-ASCII"), reverse: false) ?? text
        var name = ""
        for character in latin.lowercased().unicodeScalars {
            if character.isASCII, character.properties.isAlphabetic || (48...57).contains(character.value) || character == "_" {
                name.unicodeScalars.append(character)
            } else if name.last != "-" { name += "-" }
            if name.utf8.count >= 80 { break }
        }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        return name.isEmpty ? fallback : name
    }

    mutating func unique(_ name: String, ext: String = "") -> String {
        let end = ext.isEmpty ? "" : "." + ext
        var candidate = name + end, number = 2
        while !taken.insert(candidate).inserted {
            candidate = "\(name)-\(number)\(end)"
            number += 1
        }
        return candidate
    }

    /// `/blog/2024/first` → `blog-2024-first`.
    static func page(_ page: WebsitePage) -> String {
        let path = WebsiteURL(page.url)?.pathAndQuery ?? ""
        return safe(path.removingPercentEncoding ?? path, or: path == "/" ? "home" : "page")
    }

    static func asset(_ asset: WebsiteAsset) -> String {
        let path = asset.urls.first.flatMap { WebsiteURL($0) }.map(WebsitePageDetails.slug) ?? ""
        return safe(((path as NSString).lastPathComponent as NSString).deletingPathExtension, or: "file")
    }
}
