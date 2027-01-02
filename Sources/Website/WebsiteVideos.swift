import Foundation

extension WebsiteBlock {
    /// A video as the page presents it. Nothing is asked to who serves it: what the page does not say is nil.
    struct Video: Codable, Equatable {
        var title: String?
        /// `file` when it is a file and not a service.
        var provider: String?
        var url: String
        /// The address of the player, when it is another one.
        var player: String?
        var poster: Image?
    }

    private static let services: [(suffix: String, name: String)] = [
        ("youtube.com", "YouTube"), ("youtube-nocookie.com", "YouTube"), ("youtu.be", "YouTube"), ("vimeo.com", "Vimeo"),
        ("dailymotion.com", "Dailymotion"), ("wistia.com", "Wistia"), ("wistia.net", "Wistia"), ("loom.com", "Loom"),
        ("twitch.tv", "Twitch"), ("ted.com", "TED"),
    ]
    static func videoService(_ address: WebsiteURL) -> String? {
        services.first { address.host == $0.suffix || address.host.hasSuffix("." + $0.suffix) }?.name
    }

    static func video(_ node: Int, _ html: WebsiteHTML, base: WebsiteURL) -> Video? {
        guard let tag = html.tag(node) else { return nil }
        let title: String? = [tag["title"], tag["aria-label"]].compactMap { $0 }.first { !$0.isEmpty }
        if tag.name == "iframe" {
            guard let url = (tag["src"] ?? tag["data-src"]).flatMap(base.resolve), let service = videoService(url) else { return nil }
            return .init(title: title, provider: service, url: url.absolute)
        }
        guard tag.name == "video" else { return nil }
        let sources = html.subtree(node).compactMap(html.tag).filter { ["video", "source"].contains($0.name) }
        guard let url = sources.lazy.compactMap({ ($0["src"] ?? $0["data-src"]).flatMap(base.resolve) }).first else { return nil }
        let poster = (tag["poster"] ?? tag["data-poster"]).flatMap { $0.isEmpty ? nil : base.resolve($0) }
        return .init(title: title, provider: "file", url: url.absolute, poster: poster.map { .init(url: $0.secured.absolute) })
    }

    /// An address that is a picture and nothing more.
    static func isPlainImage(_ url: WebsiteURL) -> Bool {
        ["jpg", "jpeg", "png", "webp", "gif"].contains((url.path as NSString).pathExtension.lowercased())
    }
}
