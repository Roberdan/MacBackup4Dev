import AppKit
import WebKit

/// One picture of a page.
struct WebsiteShot: Sendable {
    /// JPEG: as PNG, a long page full of photographs is over 30 MB.
    var data: Data
    var width: Int
    var height: Int
    /// The page is longer than the picture.
    var isCut = false
    /// Photographed while it was still loading or moving.
    var isUnsettled = false
    var imagesNotLoaded = 0
    /// Nil when nothing was asked, or the page did not answer.
    var layout: WebsitePageLayout.Screen?
    /// The rules this page uses, with the addresses of the copy. Only on the desktop screen.
    var styles: String?
}

enum WebsiteScreen: String, CaseIterable {
    case desktop, mobile

    var size: CGSize { self == .desktop ? CGSize(width: 1440, height: 900) : CGSize(width: 390, height: 844) }
    var file: String { "shot-\(rawValue).jpg" }
    /// In copies made before the pictures were JPEG: still read, no longer written.
    var oldFile: String { "shot-\(rawValue).png" }
}

enum WebsiteCameraError: LocalizedError, Equatable {
    case noWindowServer, notOnMainThread, timedOut, crashed, cancelled, failed(String)

    var errorDescription: String? {
        switch self {
        case .noWindowServer: return "nessuna sessione grafica aperta"
        case .notOnMainThread: return "chiamata fuori dal thread principale"
        case .timedOut: return "tempo scaduto"
        case .crashed: return "la pagina ha fatto chiudere WebKit"
        case .cancelled: return "interrotta"
        case .failed(let why): return why
        }
    }
}

/// Photographs a copy made by `WebsiteRenderCopy`.
protocol WebsiteCamera {
    /// `page` is the `index.html` of a folder that holds everything the page may read.
    /// With a probe, the page is measured too.
    func shoot(_ page: URL, on screen: WebsiteScreen, probe: WebsiteProbe?, isCancelled: @escaping () -> Bool) throws -> WebsiteShot
}

extension WebsiteCamera {
    func shoot(_ page: URL, on screen: WebsiteScreen, isCancelled: @escaping () -> Bool) throws -> WebsiteShot {
        try shoot(page, on: screen, probe: nil, isCancelled: isCancelled)
    }
}

/// Draws archived pages in WebKit, with their scripts running and no way out to the network.
///
/// What was measured on the network (macOS 27, a page trying everything against a local server):
/// - the content rules stop every HTTP request, WebSocket and preconnection;
/// - they do not see WebRTC, which sent UDP packets: `guardScript` takes it away, in every frame;
/// - the policy in the copy (`WebsiteRenderCopy.policy`) stops forms and requests on its own;
/// - every navigation after the first is refused.
///
/// The web view is in no window. Such a page is painted only where it is scrolled and gets no
/// animation frames: so it is photographed one screen at a time, frames are played by a timer and the
/// animations of the style sheets are brought to their end.
final class WebsiteRenderer: WebsiteCamera {
    struct Limits {
        var load: TimeInterval = 30
        var settle: TimeInterval = 8
        /// Of one answer from the page: a script that never ends gives none.
        var answer: TimeInterval = 10
        /// To measure a page or go through its style sheets.
        var measure: TimeInterval = 30
        /// A longer page (an endless list) is cut.
        var height = 16_000
        var quality = 0.8
    }

    private let rules: WKContentRuleList
    private let limits: Limits

    /// Pages must be inside `folder`: nothing else on the disk can be loaded.
    init(folder: URL, limits: Limits = Limits()) throws {
        guard Thread.isMainThread else { throw WebsiteCameraError.notOnMainThread }
        // Without one (ssh, a server) AppKit would end the process.
        guard CGSessionCopyCurrentDictionary() != nil else { throw WebsiteCameraError.noWindowServer }
        self.limits = limits
        rules = try MainActor.assumeIsolated {
            // The app has its own already; the command line must not show up in the Dock.
            if NSApp == nil { NSApplication.shared.setActivationPolicy(.prohibited) }
            return try Self.compileRules(allowing: folder)
        }
    }

    func shoot(_ page: URL, on screen: WebsiteScreen, probe: WebsiteProbe?, isCancelled: @escaping () -> Bool) throws -> WebsiteShot {
        guard Thread.isMainThread else { throw WebsiteCameraError.notOnMainThread }
        return try MainActor.assumeIsolated {
            // The process of a page ends with its view: a script that never stops would keep a processor busy.
            try autoreleasepool {
                let session = Session(rules: rules, limits: limits, screen: screen, isCancelled: isCancelled)
                defer { session.close() }
                return try session.shoot(page, probe)
            }
        }
    }

    // MARK: - Isolation

    /// Everything is blocked, then the folder is let through. `data:` and `blob:` never leave the page.
    static func ruleSource(allowing folder: URL) throws -> String {
        let path = NSRegularExpression.escapedPattern(for: folder.absoluteString).replacingOccurrences(of: "\\/", with: "/")
        func rule(_ filter: String, _ action: String) -> [String: Any] {
            ["trigger": ["url-filter": filter, "url-filter-is-case-sensitive": true], "action": ["type": action]]
        }
        let allowed: [String] = ["^" + path, "^data:", "^blob:"]
        let rules: [[String: Any]] = [rule(".*", "block")] + allowed.map { rule($0, "ignore-previous-rules") }
        return String(decoding: try JSONSerialization.data(withJSONObject: rules), as: UTF8.self)
    }

    @MainActor private static func compileRules(allowing folder: URL) throws -> WKContentRuleList {
        let compiled = folder.appendingPathComponent("rules", isDirectory: true)
        try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
        guard let store = WKContentRuleListStore(url: compiled) else { throw WebsiteCameraError.failed("WebKit non disponibile") }
        let source = try ruleSource(allowing: folder)
        var answer: Result<WKContentRuleList, Error>?
        store.compileContentRuleList(forIdentifier: "archive", encodedContentRuleList: source) { list, error in
            answer = list.map { .success($0) } ?? .failure(WebsiteCameraError.failed(error?.localizedDescription ?? "WebKit"))
        }
        try wait(30, isCancelled: { false }) { answer != nil }
        guard let answer else { throw WebsiteCameraError.timedOut }
        return try answer.get()
    }

    /// Runs before the page, in every frame. What cannot be configured is taken away for good.
    private static let guardScript = """
    for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'WebTransport', 'speechSynthesis'])
        Object.defineProperty(window, name, { value: undefined, writable: false, configurable: false });
    window.requestAnimationFrame = draw => setTimeout(() => draw(performance.now()), 16);
    window.cancelAnimationFrame = clearTimeout.bind(window);
    Object.defineProperty(document, 'hidden', { get: () => false });
    Object.defineProperty(document, 'visibilityState', { get: () => 'visible' });
    """

    @MainActor static func configuration(rules: WKContentRuleList) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(rules)
        configuration.userContentController.addUserScript(
            WKUserScript(source: guardScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // It would ask Apple or Google about the address.
        configuration.preferences.isFraudulentWebsiteWarningEnabled = false
        // Nobody wants music at three in the morning.
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.allowsAirPlayForMediaPlayback = false
        return configuration
    }

    /// Lets WebKit work until something happens. False when the time is over.
    @MainActor @discardableResult
    private static func wait(_ limit: TimeInterval, isCancelled: () -> Bool, until isDone: () -> Bool) throws -> Bool {
        let end = Date().addingTimeInterval(limit)
        while !isDone() {
            if isCancelled() { throw WebsiteCameraError.cancelled }
            guard Date() < end else { return false }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return true
    }

    // MARK: - One picture

    @MainActor private final class Session: NSObject, WKNavigationDelegate {
        private let limits: Limits
        private let screen: WebsiteScreen
        private let isCancelled: () -> Bool
        private let view: WKWebView
        private var page: URL?
        private var isLoaded = false
        private var isStarted = false
        private var problem: WebsiteCameraError?

        init(rules: WKContentRuleList, limits: Limits, screen: WebsiteScreen, isCancelled: @escaping () -> Bool) {
            (self.limits, self.screen, self.isCancelled) = (limits, screen, isCancelled)
            view = WKWebView(frame: CGRect(origin: .zero, size: screen.size), configuration: WebsiteRenderer.configuration(rules: rules))
            super.init()
            view.navigationDelegate = self
        }

        func close() {
            view.navigationDelegate = nil
            view.stopLoading()
        }

        func shoot(_ page: URL, _ probe: WebsiteProbe?) throws -> WebsiteShot {
            self.page = page
            view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
            var shot = WebsiteShot(data: Data(), width: Int(screen.size.width), height: 0)
            shot.isUnsettled = try !wait(limits.load) { isLoaded }
            guard isStarted else { throw WebsiteCameraError.timedOut }

            // Going down the page makes it load what waits to be seen. Its scripts first need the time to
            // start watching: the walk itself takes a few milliseconds.
            let scale = try number("devicePixelRatio")
            _ = try settle()
            try walk { _ in _ = try snapshot(width: 72) }
            if try !settle() { shot.isUnsettled = true }
            shot.imagesNotLoaded = Int(try number(Self.imagesNotLoaded))
            // Before anything of the page is moved for the picture.
            if let probe { shot.layout = try layout(probe) }
            _ = try ask(Self.unstick)

            let full = try height()
            shot.height = min(full, limits.height)
            shot.isCut = full > limits.height
            shot.data = try draw(height: shot.height, scale: max(1, scale))
            // Last: on a large site it takes longer than everything else, and a failure must not cost the picture.
            if probe != nil, screen == .desktop {
                do { shot.styles = try styles(page) } catch let error where error as? WebsiteCameraError != .cancelled {
                    Log.warn("Website: the style sheets of a page could not be read: \(error.localizedDescription)")
                }
            }
            return shot
        }

        // MARK: Measures

        private func layout(_ probe: WebsiteProbe) throws -> WebsitePageLayout.Screen? {
            for _ in 0..<20 where try number("document.fonts.status === 'loading' ? 1 : 0") == 1 { try wait(0.1) { false } }
            let nodes: [Any] = probe.nodes.map { $0.map { $0 as Any } ?? NSNull() }
            guard let text = try measure(WebsiteProbe.layout, ["nodes": nodes, "items": probe.items, "base": probe.base]) else { return nil }
            return try? JSONDecoder().decode(WebsitePageLayout.Screen.self, from: Data(text.utf8))
        }

        /// The copy of a page is a folder: its style sheets are beside it.
        private func styles(_ page: URL) throws -> String? {
            let files = try FileManager.default.contentsOfDirectory(at: page.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            let sheets = Dictionary(files.filter { $0.pathExtension == "css" }.compactMap { file in
                (try? Data(contentsOf: file)).map { (file.lastPathComponent, String(decoding: $0, as: UTF8.self)) }
            }, uniquingKeysWith: { first, _ in first })
            return try measure(WebsiteProbe.styles, ["sheets": sheets, "html": String(decoding: Data(contentsOf: page), as: UTF8.self)])
        }

        /// Nil when the page gives no answer: it has its picture all the same.
        private func measure(_ script: String, _ arguments: [String: Any]) throws -> String? {
            var answer: Result<Any, Error>?
            view.callAsyncJavaScript(script, arguments: arguments.merging(["mark": WebsitePageRewriter.mark]) { $1 }, in: nil, in: .defaultClient) { answer = $0 }
            _ = try wait(limits.measure) { answer != nil }
            if case .failure(let error) = answer { Log.warn("Website: a page could not be measured: \(error)") }
            return try? answer?.get() as? String
        }

        private func draw(height: Int, scale: Double) throws -> Data {
            let width = Int(screen.size.width)
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw WebsiteCameraError.failed("memoria insufficiente")
            }
            canvas.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
            try walk { top in
                _ = try ask(Self.finishAnimations)
                let tile = try snapshot(width: screen.size.width / scale)
                canvas.draw(tile, in: CGRect(x: 0, y: Double(height) - top - screen.size.height,
                                             width: screen.size.width, height: screen.size.height))
                // A menu fixed to the window is in the first screen: once is enough.
                if top == 0 { _ = try ask(Self.hideFixed) }
            }
            let data = NSMutableData()
            guard let image = canvas.makeImage(),
                  let file = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
                throw WebsiteCameraError.failed("immagine non creata")
            }
            CGImageDestinationAddImage(file, image, [kCGImageDestinationLossyCompressionQuality: limits.quality] as CFDictionary)
            guard CGImageDestinationFinalize(file) else { throw WebsiteCameraError.failed("immagine non creata") }
            return data as Data
        }

        /// Stops at every screen of the page, from the top; the last one overlaps the one before.
        private func walk(_ visit: (Double) throws -> Void) throws {
            var top = 0.0
            while true {
                let reached = try number("(scrollTo({ left: 0, top: \(Int(top)), behavior: 'instant' }), scrollY)")
                try autoreleasepool { try visit(reached) }
                top += screen.size.height
                guard top < Double(min(try height(), limits.height)), reached + screen.size.height >= top else { break }
            }
        }

        /// No image on its way and a height that stays the same.
        private func settle() throws -> Bool {
            let end = Date().addingTimeInterval(limits.settle)
            var last = -1, quiet = 0
            while quiet < 5 {
                guard Date() < end else { return false }
                let now = try height()
                quiet = try now == last && number(Self.imagesPending) == 0 ? quiet + 1 : 0
                last = now
                try wait(0.1) { false }
            }
            return true
        }

        // MARK: Questions to the page

        private static let imagesPending = "Array.from(document.images).filter(i => i.currentSrc && !i.complete).length"
        private static let imagesNotLoaded = """
        Array.from(document.images).filter(i => !i.naturalWidth && (i.getAttribute('src') || i.getAttribute('srcset')
            || i.dataset.src || i.dataset.srcset || i.dataset.image)).length
        """
        private static func restyle(_ position: String, _ change: String) -> String {
            """
            (() => { for (const e of document.querySelectorAll('body *')) if (getComputedStyle(e).position === '\(position)') { \(change) } return 0 })()
            """
        }
        /// Without a window they move only while a picture is taken, and often start transparent: a header or a
        /// photograph that fades in would not be seen. One without an end is taken away.
        private static let finishAnimations = """
        (() => { for (const a of document.getAnimations()) { try { a.finish() } catch { a.cancel() } } return 0 })()
        """
        private static let hideFixed = restyle("fixed", "e.style.setProperty('visibility', 'hidden', 'important')")
        /// Otherwise it would follow the page down, and be in every screen.
        private static let unstick = restyle("sticky", """
            e.style.setProperty('position', 'relative', 'important'); e.style.setProperty('inset', 'auto', 'important')
            """)

        private func height() throws -> Int {
            max(1, Int(try number("Math.max(document.documentElement.scrollHeight, document.body ? document.body.scrollHeight : 0)")))
        }

        private func number(_ script: String) throws -> Double {
            guard let number = try ask(script) as? NSNumber else { throw WebsiteCameraError.failed("risposta inattesa dalla pagina") }
            return number.doubleValue
        }

        /// In a world of its own: the page cannot see or alter these questions.
        private func ask(_ script: String) throws -> Any? {
            var answer: Result<Any, Error>?
            view.evaluateJavaScript(script, in: nil, in: .defaultClient) { answer = $0 }
            guard try wait(limits.answer, until: { answer != nil }), let answer else { throw WebsiteCameraError.timedOut }
            do { return try answer.get() } catch { throw problem ?? .failed(error.localizedDescription) }
        }

        private func snapshot(width: Double) throws -> CGImage {
            let configuration = WKSnapshotConfiguration()
            configuration.snapshotWidth = NSNumber(value: width)
            var answer: (NSImage?, Error?)?
            view.takeSnapshot(with: configuration) { answer = ($0, $1) }
            guard try wait(limits.answer, until: { answer != nil }), let answer else { throw WebsiteCameraError.timedOut }
            guard let image = answer.0?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                throw problem ?? .failed(answer.1?.localizedDescription ?? "immagine vuota")
            }
            return image
        }

        @discardableResult
        private func wait(_ limit: TimeInterval, until isDone: () -> Bool) throws -> Bool {
            let isDone = try WebsiteRenderer.wait(limit, isCancelled: isCancelled) { problem != nil || isDone() }
            if let problem { throw problem }
            return isDone
        }

        // MARK: WKNavigationDelegate

        /// The page itself, once. Then nothing: not a link, a form, a frame or a new window.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            guard let page, action.request.url == page, action.targetFrame?.isMainFrame == true else { return decisionHandler(.cancel) }
            self.page = nil
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { isStarted = true }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { isLoaded = true }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if !isStarted { problem = .failed(error.localizedDescription) }
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { problem = .crashed }
    }
}
