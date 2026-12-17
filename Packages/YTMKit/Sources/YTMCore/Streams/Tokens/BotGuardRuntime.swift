import Foundation
import Synchronization
import WebKit

/// BotGuard's VM, which needs a browser, in a hidden web view on a blank youtube.com page that may load nothing, so
/// all its traffic goes through the app; Safari's name, as the engine is WebKit and BotGuard can tell
@MainActor
final class BotGuardRuntime: NSObject, WKNavigationDelegate {
    private static let origin = URL(string: "https://www.youtube.com/")
    private static let ruleListIdentifier = "LilyBotGuard-v1"
    private static let blockAll = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#
    /// Every step in the page has a time limit, as a VM that never answers would hold songs
    private static let prelude = """
        const within = (promise, ms) => Promise.race([promise, new Promise((_, fail) => setTimeout(() => fail(new Error('timed out')), ms))]);
        """

    /// Compiled once, as compiling writes it to disk
    private static var blocker: WKContentRuleList?

    private let view: WKWebView
    private var loading: CheckedContinuation<Void, any Error>?
    private var loaded = false
    private let terminated = Atomic(false)

    /// The system may end the web view's process at any time, most often in the background
    nonisolated var hasTerminated: Bool { terminated.load(ordering: .relaxed) }

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        view.customUserAgent = Browser.safari
        super.init()
        view.navigationDelegate = self
    }

    /// The token cache lets go of it off the main thread, where a web view must never be torn down
    isolated deinit {
        view.stopLoading()
    }

    func load() async throws {
        try Task.checkCancellation()
        if Self.blocker == nil, let store = WKContentRuleListStore.default() {
            // Reuse the compiled list already on disk so launches don't recompile and rewrite it
            let cached: WKContentRuleList? = await withCheckedContinuation { continuation in
                store.lookUpContentRuleList(forIdentifier: Self.ruleListIdentifier) { list, _ in
                    continuation.resume(returning: list)
                }
            }
            if let cached {
                Self.blocker = cached
            } else if Self.blocker == nil {
                Self.blocker = try await store.compileContentRuleList(
                    forIdentifier: Self.ruleListIdentifier, encodedContentRuleList: Self.blockAll)
            }
        }
        try Task.checkCancellation()
        guard let origin = Self.origin, let blocker = Self.blocker else { throw BotGuardFailure.page }
        view.configuration.userContentController.add(blocker)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                // Still on MainActor, so onCancel's Task cannot run before loading is set
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                loading = continuation
                view.loadHTMLString("<!DOCTYPE html><html><head></head><body></body></html>", baseURL: origin)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelLoad()
            }
        }
    }

    /// Starts the VM and returns its attestation, keeping the signals that make the minter
    func snapshot(_ challenge: BotGuardChallenge, interpreter: String) async throws -> String {
        let response = try await view.callAsyncJavaScript(Self.prelude + """
            window.yt = { config_: JSON.parse(config) };
            new Function(interpreter)();
            const vm = window[globalName];
            if (typeof vm?.a !== 'function') throw new Error('no VM');
            const snapshot = await within(new Promise(started => vm.a(program, started, true, undefined, () => {}, [[], []], undefined, false, [() => {}, () => {}, () => {}, () => {}, () => {}])), 10000);
            const signals = [];
            const response = await within(new Promise(done => snapshot(done, [undefined, undefined, signals, undefined])), 10000);
            window.lilyBotGuard = { signals };
            return response;
            """, arguments: [
                "config": challenge.config, "interpreter": interpreter, "program": challenge.program,
                "globalName": challenge.globalName,
            ], in: nil, contentWorld: .page)
        guard let response = response as? String, !response.isEmpty else { throw BotGuardFailure.vm }
        return response
    }

    /// `integrityToken` in standard base64
    func startMinter(integrityToken: String) async throws {
        _ = try await view.callAsyncJavaScript(Self.prelude + """
            const raw = atob(token);
            const bytes = new Uint8Array(raw.length);
            for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);
            const factory = window.lilyBotGuard?.signals[0];
            if (typeof factory !== 'function') throw new Error('no minter');
            const mint = await within(factory(bytes), 10000);
            if (typeof mint !== 'function') throw new Error('no minter');
            window.lilyBotGuard.mint = mint;
            """, arguments: ["token": integrityToken], in: nil, contentWorld: .page)
    }

    /// A web-safe base64 token, padded
    func mint(_ identifier: String) async throws -> String {
        let token = try await view.callAsyncJavaScript(Self.prelude + """
            const mint = window.lilyBotGuard?.mint;
            if (typeof mint !== 'function') throw new Error('no minter');
            const bytes = await within(mint(new TextEncoder().encode(identifier)), 5000);
            if (!(bytes instanceof Uint8Array) || bytes.length === 0) throw new Error('no token');
            return btoa(String.fromCharCode(...bytes)).replace(/\\+/g, '-').replace(/\\//g, '_');
            """, arguments: ["identifier": identifier], in: nil, contentWorld: .page)
        guard let token = token as? String, !token.isEmpty else { throw BotGuardFailure.vm }
        return token
    }

    /// The blank page only: whatever the VM tries to open stays shut
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard !loaded, action.request.url == Self.origin, !action.shouldPerformDownload else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        loaded = true
        loading?.resume()
        loading = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: any Error) {
        failLoad()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: any Error) {
        failLoad()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        terminated.store(true, ordering: .relaxed)
        failLoad()
    }

    private func failLoad() {
        loading?.resume(throwing: BotGuardFailure.page)
        loading = nil
    }

    private func cancelLoad() {
        view.stopLoading()
        loading?.resume(throwing: CancellationError())
        loading = nil
    }
}

enum BotGuardFailure: Error {
    /// YouTube's page or answer lacked what BotGuard needs
    case page
    /// The VM gave no attestation or no tokens
    case vm
    /// GenerateIT refused the attestation
    case refused
    /// The web view stopped answering
    case timedOut
}
