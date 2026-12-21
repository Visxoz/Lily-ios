import CryptoKit
import UIKit
import WebKit
import YTMCore

/// A site's Cloudflare check, which passes only a real browser in a window: run in an all but transparent web view
/// on the screen. Given the app, one wanting a tap is shown on a card, else it ends as wanting one.
@MainActor
final class PassCheck: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    /// The site's check page, the script that hands its token over and a store of its own, so two checks never clear
    /// each other's
    nonisolated struct Site: Sendable {
        let host: String
        let script: String
        let storeID: UUID
        /// Cookies and storage kept between checks, so Cloudflare knows the phone again; else only HTTP caches are
        let remembers: Bool

        /// Set while the store waits to be emptied, so a wipe an app killed mid-way left still happens
        var clearKey: String { "PassCheck.clear.\(storeID.uuidString)" }

        /// Better Lyrics' page posts its answer to its parent, which for a page alone is itself: no other frame's is
        /// taken. Only a type and a token of a sane length are passed on. HTTP caches stay warm.
        static let lyrics = Site(
            host: LyricsHub.host,
            script: """
                addEventListener('message', e => {
                  if (e.origin !== 'https://\(LyricsHub.host)') return
                  const type = e.data?.type, token = e.data?.token
                  if (typeof type !== 'string' || type.length > 32 || !type.startsWith('turnstile-')) return
                  if (type !== 'turnstile-token') return webkit.messageHandlers.\(PassCheck.handler).postMessage({ type })
                  if (typeof token === 'string' && token.length <= \(PassCheck.longestToken)) webkit.messageHandlers.\(PassCheck.handler).postMessage({ type, token })
                })
                """,
            storeID: UUID(uuid: (0x7c, 0x3b, 0x91, 0x4e, 0x52, 0x0a, 0x4d, 0x8b, 0x9f, 0x62, 0x31, 0x08, 0xe4, 0x75, 0xc3, 0x19)),
            remembers: false
        )

        /// Monochrome's page posts only to its own app, so the widget's hidden field is read as it fills. Its web data
        /// stays until Lossless goes off, so a phone Cloudflare knows may skip the tap.
        static let monochrome = Site(
            host: "monochrome.st",
            script: """
                {
                  const poll = setInterval(() => {
                    const token = document.getElementsByName('cf-turnstile-response')[0]?.value
                    if (typeof token !== 'string' || !token) return
                    clearInterval(poll)
                    if (token.length <= \(PassCheck.longestToken)) webkit.messageHandlers.\(PassCheck.handler).postMessage({ type: 'turnstile-token', token })
                  }, 400)
                }
                """,
            storeID: UUID(uuid: (0x2e, 0x86, 0x5d, 0xc1, 0x0b, 0x47, 0x4f, 0x13, 0xa9, 0x3c, 0x6e, 0xd2, 0x17, 0x58, 0xb4, 0x0f)),
            remembers: true
        )

        static let all = [lyrics, monochrome]
    }

    /// Empties `site`'s store, as when its feature goes off: marked at once, so a check started before the wipe empties
    /// it first, and wiped as soon as no check uses it
    nonisolated static func forget(_ site: Site) {
        UserDefaults.standard.set(true, forKey: site.clearKey)
        Task { @MainActor in
            // Only the listener toggles, so a card may come again at once
            lastCard = nil
            if running[site.storeID] == nil { await wipeIfMarked(site) }
        }
    }

    /// Made first, as removing a store by id before WebKit is up crashes it
    private static func wipeIfMarked(_ site: Site) async {
        guard UserDefaults.standard.bool(forKey: site.clearKey) else { return }
        await WKWebsiteDataStore(forIdentifier: site.storeID)
            .removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        UserDefaults.standard.removeObject(forKey: site.clearKey)
    }

    /// Waits for an earlier check on the same store, so one ending never clears another's. Given `app`, a widget
    /// wanting a tap goes on a card in its theme.
    static func run(_ site: Site, over app: AppModel? = nil) async -> LyricsHub.Check {
        let earlier = running[site.storeID]
        let current = Task {
            _ = await earlier?.value
            return Task.isCancelled ? .skipped : await check(site, over: app)
        }
        running[site.storeID] = current
        let outcome = await withTaskCancellationHandler { await current.value } onCancel: { current.cancel() }
        if running[site.storeID] == current {
            running[site.storeID] = nil
            await wipeIfMarked(site)
        }
        return outcome
    }

    private static func check(_ site: Site, over app: AppModel?) async -> LyricsHub.Check {
        // Any store left marked, as by an app killed mid-wipe, bar one another check is using
        for marked in Site.all where marked.storeID == site.storeID || running[marked.storeID] == nil {
            await wipeIfMarked(marked)
        }
        let proxies = await Proxy.loadConfigurations()
        guard let window = UIApplication.shared.activeWindow else { return .skipped }
        let check = PassCheck(site, over: app)
        if let token = await check.run(in: window, proxies: proxies) { return .passed(token: token) }
        if let ended = check.ended { return ended }
        // Left part way through, the page stalls, which is no failure of the check
        guard UIApplication.shared.applicationState == .active else { return .skipped }
        return check.shown ? .needsTap : .failed(check.failure ?? (check.sawOddBox ? .oddBox : .noBox))
    }

    nonisolated private static let handler = "lily"
    /// The last check on each store, which a later one waits on
    private static var running: [UUID: Task<LyricsHub.Check, Never>] = [:]
    /// When a card last went up, so one comes at most every half hour, an ignored one counting too
    private static var lastCard: ContinuousClock.Instant?
    private static let cardGap = Duration.seconds(30 * 60)
    /// Cloudflare's widget, the one host the page's frames may load
    private static let widgetHost = "challenges.cloudflare.com"
    /// Time for the widget to retry an error of its own once or twice.
    private static let limit = Duration.seconds(20)
    /// Time for the listener to notice the card and tap, within Monochrome's renewal limit
    private static let tapLimit = Duration.seconds(120)
    /// WebRTC, sharing and the clipboard gone from each frame's own document; a frame made later from script may keep them
    private static let noReach = """
        for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCSessionDescription', 'RTCIceCandidate', 'RTCDataChannel']) {
          try { delete window[name]; window[name] = undefined } catch {}
        }
        for (const name of ['share', 'canShare', 'clipboard']) {
          try { delete Navigator.prototype[name] } catch {}
        }
        try { Document.prototype.execCommand = () => false } catch {}
        """
    /// In every frame: no picker, file or date sheet opens and nothing typed takes focus, leaving the widget's checkbox be;
    /// a detached `click()` or `showPicker()` slips past, which the delegate's denials and the unkeyable card still hold
    private static let noInput = """
        {
          const picker = t => t?.tagName === 'SELECT' || t?.tagName === 'INPUT' && ['file', 'date', 'datetime-local', 'month', 'week', 'time', 'color'].includes(t.type)
          const typed = t => t?.isContentEditable || t?.tagName === 'TEXTAREA' || t?.tagName === 'SELECT' || t?.tagName === 'INPUT' && !['checkbox', 'radio', 'button', 'submit', 'reset', 'image', 'hidden', 'range'].includes(t.type)
          for (const type of ['click', 'mousedown', 'pointerdown', 'touchstart']) {
            addEventListener(type, e => { if (picker(e.composedPath()[0])) { e.preventDefault(); e.stopImmediatePropagation() } }, true)
          }
          addEventListener('focusin', e => { const t = e.composedPath()[0]; if (typed(t)) t.blur() }, true)
        }
        """
    /// The page has no viewport of its own, so it'd lay out 980 wide and shrink the widget to under half its size
    private static let viewport = """
        {
          const fit = () => {
            if (document.querySelector('meta[name=viewport]')) return
            const meta = document.createElement('meta')
            meta.name = 'viewport'
            meta.content = 'width=device-width, initial-scale=1'
            ;(document.head ?? document.documentElement).appendChild(meta)
          }
          fit()
          document.addEventListener('DOMContentLoaded', fit)
        }
        """
    /// Turnstile's tokens run to about 2 KB, so anything far longer isn't one
    nonisolated private static let longestToken = 4096

    private let site: Site
    /// Given only where a card may show, for its theme
    private let app: AppModel?
    private var answer: CheckedContinuation<String?, Never>?
    private var deadline: Task<Void, Never>?
    private var card: PassCard?
    private var keyboard: (any NSObjectProtocol)?

    /// Whether Cloudflare's box showed itself, which out of its hidden size is for a tap or an error
    private var shown = false
    /// How the card ended it, if it did
    private var ended: LyricsHub.Check?
    /// Ticks in a row the card's box failed its checks
    private var failedTicks = 0
    /// Why it didn't pass, where something said
    private var failure: LyricsHub.Check.Failure?
    /// A box showed at a size Turnstile never has
    private var sawOddBox = false
    /// The box's frame in the page's view, nothing if something else sits on its centre. Where the page can see
    /// Cloudflare's frame it must come from Cloudflare; in a closed shadow root only the host element can be checked
    private static let boxScript = """
        const box = document.querySelector('#w, .cf-turnstile')
        const frame = box?.querySelector('iframe')
        const target = frame ?? box
        if (!target) return null
        if (frame) { try { if (new URL(frame.src).host !== '\(widgetHost)') return null } catch { return null } }
        const rect = target.getBoundingClientRect()
        const hit = document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2)
        if (frame ? hit !== frame : !box.contains(hit)) return null
        return [rect.x, rect.y, rect.width, rect.height]
        """

    private init(_ site: Site, over app: AppModel?) {
        self.site = site
        self.app = app
    }

    private func run(in window: UIWindow, proxies: [ProxyConfiguration]) async -> String? {
        guard let page = URL(string: "https://\(site.host)/challenge") else { return nil }
        // Isolated so Turnstile's scripts hit disk cache without touching default or sign-in WebKit state
        let store = WKWebsiteDataStore(forIdentifier: site.storeID)
        let cleared = WKWebsiteDataStore.allWebsiteDataTypes().subtracting([WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache])
        if !site.remembers { await store.removeData(ofTypes: cleared, modifiedSince: .distantPast) }
        store.proxyConfigurations = proxies
        let token = await loadToken(page: page, in: window, store: store)
        if !site.remembers { await store.removeData(ofTypes: cleared, modifiedSince: .distantPast) }
        return token
    }

    /// Runs the check in its own scope so the web view is torn down and released before `store.removeData` runs
    private func loadToken(page: URL, in window: UIWindow, store: WKWebsiteDataStore) async -> String? {
        guard let rules = await rules() else {
            failure = .pageFailed
            return nil
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.userContentController.add(rules)
        configuration.preferences.isTextInteractionEnabled = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Nothing plays, so the page can't take or duck Lily's audio session
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = false
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let scripts = configuration.userContentController
        // In Lily's own script world, so the page's scripts can't post to the handler; the DOM and messages still reach it
        scripts.addUserScript(WKUserScript(source: site.script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        scripts.addUserScript(WKUserScript(source: Self.viewport, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        scripts.addUserScript(WKUserScript(source: Self.noInput, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient))
        scripts.add(self, contentWorld: .defaultClient, name: Self.handler)
        // Turnstile probes WebRTC, which asks STUN servers (Google's too) past the rules and the proxy; it passes without
        scripts.addUserScript(WKUserScript(source: Self.noReach, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        // At the window's size from the start, so the page lays the box out where it stays
        let view = WKWebView(frame: window.bounds, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        await view.setAllMediaPlaybackSuspended(true)
        window.addSubview(view)
        view.load(URLRequest(url: page))
        end(after: Self.limit)
        let watching = app == nil ? nil : Task { await watch(view, in: window) }
        // Cancelled as its feature goes off, ending the check at once
        let token = await withTaskCancellationHandler {
            await withCheckedContinuation { answer = $0 }
        } onCancel: {
            Task { @MainActor in self.finish(nil) }
        }
        watching?.cancel()
        deadline?.cancel()
        if let keyboard { NotificationCenter.default.removeObserver(keyboard) }
        card?.close()
        card = nil
        if token == nil, !shown, let last = await box(in: view) {
            shown = Self.isWidget(last.size)
            if !shown, last.height > 8 { sawOddBox = true }
        }
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.removeFromSuperview()
        // The controller holds its handler, which would otherwise keep this alive.
        scripts.removeScriptMessageHandler(forName: Self.handler, contentWorld: .defaultClient)
        return token
    }

    /// Every web load but the site's own and Cloudflare's widget is blocked, scripts' fetches too, and media everywhere
    private func rules() async -> WKContentRuleList? {
        func allow(_ host: String) -> [String: Any] {
            ["trigger": ["url-filter": "^https://\(host.replacingOccurrences(of: ".", with: "\\."))/"], "action": ["type": "ignore-previous-rules"]]
        }
        let block: [[String: Any]] = ["^https?://", "^wss?://"].map { ["trigger": ["url-filter": $0], "action": ["type": "block"]] }
        let media: [String: Any] = ["trigger": ["url-filter": ".*", "resource-type": ["media"]], "action": ["type": "block"]]
        guard let ruleStore = WKContentRuleListStore.default(),
              let data = try? JSONSerialization.data(withJSONObject: block + [allow(site.host), allow(Self.widgetHost), media], options: .sortedKeys)
        else { return nil }
        // Named by its rules, so a list is compiled once and one with other rules is never reused
        let name = "PassCheck." + SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
        if let kept = try? await ruleStore.contentRuleList(forIdentifier: name) { return kept }
        return try? await ruleStore.compileContentRuleList(forIdentifier: name, encodedContentRuleList: String(decoding: data, as: UTF8.self))
    }

    /// Ends the check `time` from now, in place of any limit before
    private func end(after time: Duration) {
        deadline?.cancel()
        deadline = Task {
            try? await Task.sleep(for: time)
            if !Task.isCancelled { finish(nil) }
        }
    }

    /// Puts the card up once the box shows itself at one of Turnstile's sizes, and keeps it on the box as that moves
    private func watch(_ view: WKWebView, in window: UIWindow) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(500))
            // Backgrounded or the scene gone, it's ended as skipped so the card never waits unseen
            if UIApplication.shared.applicationState == .background || window.windowScene == nil { return finish(nil) }
            // Anything else the page shows never reaches the card, and a card whose box stops passing is taken down
            let measured = await box(in: view)
            if let measured, measured.height > 8, !Self.isWidget(measured.size) { sawOddBox = true }
            guard let found = measured.flatMap({ Self.isWidget($0.size) ? $0 : nil }) else {
                failedTicks = card == nil ? 0 : failedTicks + 1
                if failedTicks >= 3 { return stop(as: .failed(.refusedBox)) }
                continue
            }
            failedTicks = 0
            guard !Task.isCancelled, answer != nil else { continue }
            shown = true
            if card == nil {
                guard UIApplication.shared.applicationState == .active, let scene = window.windowScene, let app else { continue }
                if let lastCard = Self.lastCard, .now - lastCard < Self.cardGap { return finish(nil) }
                Self.lastCard = .now
                // So a keyboard already up neither covers Not now nor ends the check
                window.endEditing(true)
                // Not now holds off checking until Lossless is toggled or the app relaunches
                card = PassCard(scene: scene, web: view, theme: app.theme) { [weak self] in self?.stop(as: .declined) }
                // The card takes no typing, so a keyboard means the page is after some
                keyboard = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) {
                    [weak self] _ in MainActor.assumeIsolated { self?.stop(as: .failed(.refusedBox)) }
                }
                end(after: Self.tapLimit)
            }
            card?.place(found)
        }
    }

    /// Turnstile's sizes: normal 300×65, compact 150×140, and flexible, 65 high and at least 300 wide
    private static func isWidget(_ size: CGSize) -> Bool {
        func near(_ value: CGFloat, _ target: CGFloat) -> Bool { abs(value - target) <= 2 }
        return near(size.height, 65) && size.width >= 298 || near(size.width, 150) && near(size.height, 140)
    }

    /// Where Cloudflare's box sits in `view`, in points, nil for numbers that aren't sane, a box out of view or a page
    /// that doesn't answer within two seconds, so a page that never yields can't hold up teardown
    private func box(in view: WKWebView) async -> CGRect? {
        let answer = Answer()
        let rect = await withCheckedContinuation { continuation in
            answer.continuation = continuation
            view.callAsyncJavaScript(Self.boxScript, arguments: [:], in: nil, in: .defaultClient) { answer.give(try? $0.get() as? [Double]) }
            answer.timer = Task { try? await Task.sleep(for: .seconds(2)); answer.give(nil) }
        }
        guard let rect, rect.count == 4, rect.allSatisfy({ $0.isFinite && abs($0) <= 100_000 }) else { return nil }
        let scale = view.scrollView.zoomScale
        let found = CGRect(x: rect[0] * scale, y: rect[1] * scale, width: rect[2] * scale, height: rect[3] * scale).intersection(view.bounds)
        return found.isEmpty ? nil : found
    }

    /// Resumes once, with the page's answer or the time limit's nil, whichever comes first
    private final class Answer {
        var continuation: CheckedContinuation<[Double]?, Never>?
        var timer: Task<Void, Never>?

        func give(_ rect: [Double]?) {
            continuation?.resume(returning: rect)
            continuation = nil
            timer?.cancel()
        }
    }

    private func stop(as outcome: LyricsHub.Check) {
        ended = outcome
        finish(nil)
    }

    private func finish(_ token: String?) {
        answer?.resume(returning: token)
        answer = nil
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        // Only the page's own frame, never Cloudflare's or another inside it
        guard message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.host == site.host, let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        // The widget renews an expired token and retries an error itself; the time limit ends one that keeps failing.
        switch type {
        case "turnstile-token": finish((body["token"] as? String).flatMap { $0.utf8.count <= Self.longestToken ? $0 : nil })
        case "turnstile-timeout":
            failure = .timedOut
            finish(nil)
        default: return
        }
    }

    /// The site's page only, with Cloudflare's frames inside it, over HTTPS, and nothing downloaded.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard !action.shouldPerformDownload, let url = action.request.url else { return .cancel }
        let isMain = action.targetFrame?.isMainFrame ?? true
        // Blank and srcdoc frames carry their parent's origin, though they may miss the user scripts, WebRTC removal included;
        // Turnstile draws its widget in a srcdoc frame, so refusing it left no box at all
        if url.scheme == "about" { return !isMain && ["about:blank", "about:srcdoc"].contains(url.absoluteString) ? .allow : .cancel }
        return url.scheme == "https" && url.host() == (isMain ? site.host : Self.widgetHost) ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: any Error) {
        failure = .pageFailed
        finish(nil)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: any Error) {
        failure = .pageFailed
        finish(nil)
    }

    /// No camera, microphone, motion, location or file the page could ask for, without asking the listener
    func webView(
        _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        .deny
    }

    func webView(
        _ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo
    ) async -> WKPermissionDecision {
        .deny
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        nil
    }

    func webView(
        _ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo
    ) async -> WKPermissionDecision {
        .deny
    }
}
