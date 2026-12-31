import Foundation

/// A script of a page. The text of an inline one is in `site/code.json`, once for the whole site.
struct WebsiteScript: Codable, Hashable {
    /// `noscript`: what is loaded in its place without scripts, usually a tracking image.
    enum Kind: String, Codable { case inline, external, noscript }
    var id: String
    var kind: Kind
    /// `head`, `body` or `block` (put in the page by its author).
    var place: String
    var src: String?
}

/// `site/code.json`: the code found in the public pages. Which panel field it was written in is not public.
struct WebsiteCode: Codable, Equatable {
    /// Page ids; empty when it is on every page.
    struct Pages: Codable, Equatable { var isEveryPage: Bool; var ids: [String] }
    struct Script: Codable, Equatable {
        var id: String; var kind: WebsiteScript.Kind; var place: String
        var src: String?; var service: String?; var code: String?; var pages: Pages
    }
    struct Tracker: Codable, Equatable { var service: String; var id: String; var pages: Pages }
    struct Widget: Codable, Equatable { var host: String; var service: String?; var pages: Pages }
    struct StyleSheet: Codable, Equatable { var sha256: String; var urls: [String]; var pages: Pages }
    struct CookieBanner: Codable, Equatable { var service: String; var isEnabled: Bool?; var settings: WebsiteJSONValue? }

    var version = 1
    var scripts: [Script] = []
    var analytics: [Tracker] = []
    var cookieBanners: [CookieBanner] = []
    var widgets: [Widget] = []
    var styleSheets: [StyleSheet] = []
    var unknown: [WebsiteUnknown] = []

    // MARK: - Scripts of a page

    /// `isPlatform` tells the scripts every site of the platform has. JSON is data, not code.
    static func scripts(in html: WebsiteHTML, base: WebsiteURL, isOwn: (WebsiteURL) -> Bool, isBlock: (Int) -> Bool,
                        isPlatform: (WebsiteURL?, String) -> Bool) -> [(script: WebsiteScript, code: String)] {
        var found: [(script: WebsiteScript, code: String)] = []
        var seen: Set<WebsiteScript> = []
        for node in html.all {
            guard let tag = html.tag(node), tag.name == "script" || tag.name == "noscript" else { continue }
            let kind: WebsiteScript.Kind, src: WebsiteURL?
            let code = html.source(html.nodes[node].inner).trimmingCharacters(in: .whitespacesAndNewlines)
            if tag.name == "noscript" {
                let loads = html.subtree(node).prefix(2000).compactMap(html.tag).filter { ["img", "iframe"].contains($0.name) }
                    .compactMap { $0["src"].flatMap(base.resolve) }
                guard loads.contains(where: { !isOwn($0.secured) }) else { continue }
                (kind, src) = (.noscript, nil)
            } else {
                let type = tag["type"]?.lowercased() ?? ""
                guard type.isEmpty || type == "module" || type.contains("javascript") else { continue }
                src = tag["src"].flatMap(base.resolve)
                kind = src == nil ? .inline : .external
                guard src != nil || !code.isEmpty else { continue }
            }
            guard !isPlatform(src, code) else { continue }
            let around = html.ancestors(node)
            let place = around.contains(where: isBlock) ? "block" : around.contains { html.tag($0)?.name == "head" } ? "head" : "body"
            let id = String(WebsiteHash.hex(Data((src?.absolute ?? code).utf8)).prefix(32))
            let script = WebsiteScript(id: id, kind: kind, place: place, src: src?.absolute)
            if seen.insert(script).inserted { found.append((script, kind == .external ? "" : code)) }
        }
        return found
    }

    // MARK: - Services

    private static let trackers: [(service: String, pattern: NSRegularExpression)] = [
        ("Google Analytics 4", #"\b(G-[A-Z0-9]{6,12})\b"#),
        ("Google Analytics", #"\b(UA-\d{4,12}-\d{1,4})\b"#),
        ("Google Tag Manager", #"\b(GTM-[A-Z0-9]{4,10})\b"#),
        ("Google Ads", #"\b(AW-\d{6,14})\b"#),
        ("Meta Pixel", #"fbq\(\s*['"]init['"]\s*,\s*['"]?(\d{5,20})"#),
        ("Meta Pixel", #"facebook\.com/tr/?\?(?:[^"'\s]*&(?:amp;)?)?id=(\d{5,20})"#),
        ("LinkedIn Insight", #"_linkedin_partner_id\s*=\s*['"]?(\d{3,12})"#),
        ("Hotjar", #"\bhjid\s*:\s*(\d{3,12})"#),
        ("TikTok Pixel", #"ttq\.load\(\s*['"]([A-Z0-9]{8,32})['"]"#),
        ("Microsoft Clarity", #"clarity\.ms/tag/([a-z0-9]{6,16})\b"#),
        ("Microsoft Clarity", #"['"]clarity['"]\s*,\s*['"]script['"]\s*,\s*['"]([a-z0-9]{6,16})['"]"#),
        ("Pinterest Tag", #"pintrk\(\s*['"]load['"]\s*,\s*['"](\d{6,20})['"]"#),
        ("Matomo", #"setSiteId['"]\s*,\s*['"]?(\d{1,8})"#),
    ].map { ($0.0, try! NSRegularExpression(pattern: $0.1)) }

    /// The numbers that connect a page to a measuring service: needed to set it up again.
    static func trackerIDs(in code: String) -> [(service: String, id: String)] {
        trackers.flatMap { tracker in
            tracker.pattern.matches(in: code, range: NSRange(code.startIndex..., in: code)).compactMap { match in
                Range(match.range(at: 1), in: code).map { (tracker.service, String(code[$0])) }
            }
        }
    }

    private static let services: [(suffix: String, name: String)] = [
        ("googletagmanager.com", "Google Tag Manager"), ("google-analytics.com", "Google Analytics"), ("connect.facebook.net", "Meta"),
        ("hotjar.com", "Hotjar"), ("clarity.ms", "Microsoft Clarity"), ("licdn.com", "LinkedIn"), ("plausible.io", "Plausible"),
        ("youtube.com", "YouTube"), ("youtube-nocookie.com", "YouTube"), ("vimeo.com", "Vimeo"), ("spotify.com", "Spotify"),
        ("soundcloud.com", "SoundCloud"), ("maps.googleapis.com", "Google Maps"), ("fonts.googleapis.com", "Google Fonts"),
        ("typekit.net", "Adobe Fonts"), ("recaptcha.net", "reCAPTCHA"), ("hcaptcha.com", "hCaptcha"), ("stripe.com", "Stripe"),
        ("paypal.com", "PayPal"), ("mailchimp.com", "Mailchimp"), ("list-manage.com", "Mailchimp"), ("hubspot.com", "HubSpot"),
        ("hs-scripts.com", "HubSpot"), ("intercom.io", "Intercom"), ("tawk.to", "Tawk.to"), ("crisp.chat", "Crisp"),
        ("calendly.com", "Calendly"), ("typeform.com", "Typeform"), ("weglot.com", "Weglot"), ("elfsight.com", "Elfsight"),
        ("instagram.com", "Instagram"), ("twitter.com", "X"), ("eventbrite.com", "Eventbrite"), ("donorbox.org", "Donorbox"),
    ]
    private static let cookieServices: [(suffix: String, name: String)] = [
        ("cookiebot.com", "Cookiebot"), ("cookielaw.org", "OneTrust"), ("onetrust.com", "OneTrust"), ("iubenda.com", "iubenda"),
        ("osano.com", "Osano"), ("usercentrics.eu", "Usercentrics"), ("cookieyes.com", "CookieYes"), ("cookie-script.com", "Cookie-Script"),
        ("termly.io", "Termly"), ("quantcast.com", "Quantcast"), ("trustarc.com", "TrustArc"), ("cookiehub.net", "CookieHub"),
    ]

    private static func name(_ host: String, in list: [(suffix: String, name: String)]) -> String? {
        list.first { host == $0.suffix || host.hasSuffix("." + $0.suffix) }?.name
    }
    static func service(_ host: String) -> String? { name(host, in: services) ?? name(host, in: cookieServices) }
    static func cookieService(_ host: String) -> String? { name(host, in: cookieServices) }
}
