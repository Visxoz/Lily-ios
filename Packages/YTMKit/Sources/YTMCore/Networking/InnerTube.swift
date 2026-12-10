import Foundation
import Synchronization

struct ContentLocale: Equatable, Sendable {
    var language: String?
    var region: String?

    static let english = ContentLocale(language: InnerTube.english)

    var hl: String {
        if let language, YouTubeLocale.isValidLanguage(language) { return language }
        return InnerTube.appLanguage
    }

    var gl: String? {
        if let region, YouTubeLocale.isValidRegion(region) { return region }
        return nil
    }
}

final class InnerTube: Sendable {
    private struct SavedLocale: Decodable {
        var contentLanguage: String?
        var contentRegion: String?
    }

    let auth: GoogleAuth
    private let store: FileStore
    private let visitor: VisitorData
    private let refusals = Refusals()
    private let localeState = Mutex<ContentLocale?>(nil)
    private let loadLock = Mutex<Void>(())

    static let english = "en"

    static let appLanguage = youTubeLanguage(Bundle.main.preferredLocalizations.first)

    static func youTubeLanguage(_ localisation: String?) -> String {
        guard let localisation else { return english }
        if localisation == "es" { return "es-419" }
        return YouTubeLocale.isValidLanguage(localisation) ? localisation : english
    }

    static let retries = 2

    static let consentCookie = "SOCS=CAISAiAD"

    init(auth: GoogleAuth, store: FileStore) {
        self.auth = auth
        self.store = store
        visitor = VisitorData(store: store, request: VisitorData.request)
    }

    func currentLocale() -> ContentLocale {
        if let cached = localeState.withLock({ $0 }) { return cached }
        return loadLock.withLock { _ in
            if let cached = localeState.withLock({ $0 }) { return cached }
            let saved = store.load(SavedLocale.self, from: .settings)
            let loaded = ContentLocale(language: saved?.contentLanguage, region: saved?.contentRegion)
            return localeState.withLock { state in
                if let existing = state { return existing }
                state = loaded
                return loaded
            }
        }
    }

    func setLocale(_ locale: ContentLocale) -> (language: Bool, region: Bool) {
        localeState.withLock { state in
            let previous = state
            state = locale
            guard let previous else { return (false, false) }
            return (previous.hl != locale.hl, previous.gl != locale.gl)
        }
    }

    @concurrent
    func post(
        _ endpoint: String, body: [String: Any] = [:], client: ClientProfile = .webRemix,
        authenticated: Bool = true, visitorData: String? = nil, needsVisitorData: Bool = true,
        retries: Int = InnerTube.retries, watchesSession: Bool = true, fieldMask: String? = nil,
        locale: ContentLocale? = nil
    ) async throws -> JSON {
        guard let url = client.url(endpoint) else {
            throw YTMError(.parse, String(localized: "The request couldn't be made."))
        }
        let resolvedVisitor: String?
        let visitorGeneration: Int?
        if let visitorData {
            resolvedVisitor = visitorData
            visitorGeneration = nil
        } else if needsVisitorData {
            resolvedVisitor = try await visitor.value()
            visitorGeneration = nil
        } else {
            let state = await visitor.cached()
            resolvedVisitor = state.value
            visitorGeneration = state.generation
        }
        let locale = locale ?? currentLocale()
        var body = body
        var context = body["context"] as? [String: Any] ?? [:]
        context["client"] = client.context(hl: locale.hl, gl: locale.gl, visitorData: resolvedVisitor)
            .merging(context["client"] as? [String: Any] ?? [:]) { $1 }
        body["context"] = context
        guard JSONSerialization.isValidJSONObject(body) else {
            throw YTMError(.parse, String(localized: "The request couldn't be made."))
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        // Skips the 2-RTT TCP and TLS handshake on cold connections to YouTube
        request.assumesHTTP3Capable = true
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        var headers = client.headers(visitorData: resolvedVisitor)
        headers["X-Goog-FieldMask"] = fieldMask
        request.allHTTPHeaderFields = headers
        let watched = watchesSession && client.isWeb && authenticated && client.origin != nil
        let counted = watched ? await auth.isSignedIn : false
        // The account's cookie the latest attempt sent: only those answers are taken in.
        var sent: String?
        let (data, _) = try await HTTP.data(
            for: request, retries: retries, refusals: counted ? refusals : nil,
            // Signed per attempt: the hash carries the time, and a pause may see the cookie renewed or removed.
            sign: { request in
                sent = nil
                guard client.isWeb else { return }
                if authenticated, let origin = client.origin, let account = await auth.headers(origin: origin) {
                    request.allHTTPHeaderFields = headers.merging(account) { $1 }
                    sent = account["Cookie"]
                } else {
                    request.setValue(Self.consentCookie, forHTTPHeaderField: "Cookie")
                }
            },
            // Whatever the status, as a browser takes them in.
            answered: { response in
                if watched, let sent { await auth.take(response, sent: sent) }
            }
        )
        let json = try JSON(data: data)
        if watched, sent != nil, Renderers.answeredSignedOut(json) {
            auth.lostSignIn()
        } else if resolvedVisitor == nil {
            await visitor.adoptIfMissing(json["responseContext", "visitorData"].string, generation: visitorGeneration)
        }
        return json
    }

    func browse(
        _ browseId: String, params: String? = nil, formData: [String: Any]? = nil,
        authenticated: Bool = true, fieldMask: String? = nil, locale: ContentLocale? = nil
    ) async throws -> JSON {
        var body: [String: Any] = ["browseId": browseId]
        if let params { body["params"] = params }
        if let formData { body["formData"] = formData }
        return try await post(
            "browse", body: body, authenticated: authenticated,
            needsVisitorData: false, fieldMask: fieldMask, locale: locale
        )
    }

    func continuation(
        _ token: String, endpoint: String = "browse", authenticated: Bool = true,
        fieldMask: String? = nil, locale: ContentLocale? = nil
    ) async throws -> JSON {
        try await post(
            endpoint, body: ["continuation": token], authenticated: authenticated,
            needsVisitorData: false, fieldMask: fieldMask, locale: locale
        )
    }

    func visitorData() async throws -> String {
        try await visitor.value()
    }

    /// Not kept yet. Callers asking together share one fetch.
    func candidateVisitorData(replacing refused: String) async throws -> String {
        try await visitor.candidate(replacing: refused)
    }

    func adoptVisitorData(_ candidate: String, replacing refused: String) async {
        await visitor.adopt(candidate, replacing: refused)
    }

    func forgetVisitorData() async {
        await visitor.forget()
    }
}

/// Saved so a launch needs no fetch, and replaced in the background once a day old. A fresh ID only replaces the saved
/// one once it has worked where the saved one failed: both failing points at the song, not the ID.
actor VisitorData {
    private struct Saved: Codable, Sendable {
        let value: String
        let fetched: Date
    }

    private static let maxAge: TimeInterval = 24 * 60 * 60
    private let store: FileStore
    private let request: @Sendable () async throws -> String
    /// Checked, as it goes into a header.
    private lazy var saved: Saved? = store.load(Saved.self, from: .visitor).flatMap { Self.isUsable($0.value) ? $0 : nil }
    /// Every caller arriving meanwhile awaits it.
    private var fetching: Task<String, any Error>?
    /// Bumped by `forget`.
    private var generation = 0

    init(store: FileStore, request: @escaping @Sendable () async throws -> String) {
        self.store = store
        self.request = request
    }

    /// A day-old saved ID is still sent while a new one is fetched behind it, so no request waits on the refresh.
    func value() async throws -> String {
        if let value = cachedValue() { return value }
        return try await fetchAndKeep()
    }

    /// The saved ID if one is held, refreshing a day-old one behind it, or nil without fetching
    func cachedValue() -> String? {
        cached().value
    }

    func cached() -> (value: String?, generation: Int) {
        guard let saved else { return (nil, generation) }
        if !Self.isFresh(saved), fetching == nil {
            let expected = generation
            Task { try? await refresh(generation: expected) }
        }
        return (saved.value, generation)
    }

    /// Keeps a visitor ID harvested from a response when none is held yet
    func adoptIfMissing(_ value: String?, generation expected: Int? = nil) {
        guard saved == nil, expected == nil || expected == generation, let value, Self.isUsable(value) else { return }
        keep(value)
    }

    /// Replaces a day-old ID; a failed fetch leaves it in use.
    private func refresh(generation expected: Int) async throws {
        // Skip if sign-out or an earlier refresh already handled this ID
        guard generation == expected, let saved, !Self.isFresh(saved) else { return }
        _ = try await fetchAndKeep()
    }

    /// Callers sharing a fetch keep it once; none keeps one `forget` overtook.
    private func fetchAndKeep() async throws -> String {
        let generation = generation
        let value = try await fetch()
        if generation == self.generation, saved.map(Self.isFresh) != true { keep(value) }
        return value
    }

    /// The saved one if another caller has replaced `refused` already, else a new one, not kept.
    func candidate(replacing refused: String) async throws -> String {
        if let saved, saved.value != refused { return saved.value }
        return try await fetch()
    }

    /// Unless another caller has replaced `refused` already or `forget` dropped it.
    func adopt(_ candidate: String, replacing refused: String) {
        guard saved?.value == refused else { return }
        keep(candidate)
    }

    /// The ID belongs to the account it was sent with; the next request fetches another.
    func forget() {
        generation += 1
        saved = nil
        fetching?.cancel()
        fetching = nil
        store.remove(.visitor)
    }

    private func fetch() async throws -> String {
        if let fetching { return try await fetching.value }
        let request = request
        let task = Task { try await request() }
        fetching = task
        // Unless `forget` let another start meanwhile.
        defer { if fetching == task { fetching = nil } }
        return try await task.value
    }

    private func keep(_ value: String) {
        let saved = Saved(value: value, fetched: .now)
        self.saved = saved
        store.save(saved, to: .visitor)
    }

    private static func isFresh(_ saved: Saved) -> Bool {
        -saved.fetched.timeIntervalSinceNow < maxAge
    }

    /// Falls back to the home page when the endpoint answers in another shape. A refusal fails at once: the page, on
    /// the same host, would be refused too.
    static func request() async throws -> String {
        let client = ClientProfile.webRemix
        guard let url = client.url("visitor_id"), let home = URL(string: "https://music.youtube.com/") else {
            throw YTMError(.parse, String(localized: "The request couldn't be made."))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.assumesHTTP3Capable = true
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "context": ["client": ["clientName": client.name, "clientVersion": client.version]],
        ])
        request.allHTTPHeaderFields = client.headers(visitorData: nil).merging(["Cookie": InnerTube.consentCookie]) { $1 }
        let (data, _) = try await HTTP.data(for: request)
        if let value = try? JSON(data: data)["responseContext", "visitorData"].string, isUsable(value) {
            return value
        }

        var page = URLRequest(url: home)
        page.assumesHTTP3Capable = true
        page.allHTTPHeaderFields = ["User-Agent": client.userAgent, "Cookie": InnerTube.consentCookie]
        let (html, _) = try await HTTP.data(for: page)
        guard let value = visitorData(inPage: String(decoding: html, as: UTF8.self)) else {
            throw YTMError(.parse, String(localized: "YouTube didn't give the app a visitor ID."))
        }
        return value
    }

    /// The first `"visitorData":"…"` in YouTube's page.
    static func visitorData(inPage html: String) -> String? {
        let marker = #""visitorData":""#
        guard let start = html.range(of: marker)?.upperBound,
              let end = html[start...].firstIndex(of: "\"")
        else { return nil }
        let value = String(html[start..<end])
        return isUsable(value) ? value : nil
    }

    /// Sent as a header with every request, so it must be one: base64url and percent escapes only.
    private static func isUsable(_ value: String) -> Bool {
        !value.isEmpty && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-%=".contains($0)) }
    }
}
