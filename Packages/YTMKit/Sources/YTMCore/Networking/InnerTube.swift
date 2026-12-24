import Foundation
import Synchronization
import zlib

struct ContentLocale: Hashable, Sendable {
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
    private let custom: URLSession?
    /// Made at the first request, never before: making it reads the proxy, locked until the phone's first unlock
    private var session: URLSession { custom ?? HTTP.api }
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
    static let gzipMinimumBytes = 512
    static let gzipOverheadBytes = 24

    static let consentCookie = "SOCS=CAISAiAD"

    init(auth: GoogleAuth, store: FileStore, session: URLSession? = nil) {
        self.auth = auth
        self.store = store
        custom = session
        visitor = VisitorData(store: store) { allowsConstrained in
            try await VisitorData.request(store: store, allowsConstrained: allowsConstrained, session: session ?? HTTP.api)
        }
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
        retries: Int = InnerTube.retries, allowsConstrained: Bool = true, watchesSession: Bool = true, takesCookies: Bool = true,
        fieldMask: String? = nil, locale: ContentLocale? = nil, identity expected: GoogleAuth.Identity? = nil
    ) async throws -> JSON {
        try Task.checkCancellation()
        if endpoint == "search", let query = body["query"] as? String, JamInvite.isPrivateText(query) {
            throw YTMError.unreadable
        }
        guard let url = client.url(endpoint) else {
            throw YTMError(.parse, String(localized: "The request couldn't be made."))
        }
        if client.id == ClientProfile.webRemix.id { RemixVersion.seedIfNeeded(store: store) }
        let accountWeb = client.isWeb && authenticated && client.origin != nil
        let watched = watchesSession && accountWeb
        let rotatesCookies = takesCookies && accountWeb
        let identity: GoogleAuth.Identity?
        if let expected {
            identity = expected
        } else {
            identity = authenticated && client.isWeb ? await auth.identity : nil
        }
        let signedIn = identity?.id != nil
        let resolvedVisitor: String?
        let visitorGeneration: Int?
        if let visitorData {
            resolvedVisitor = visitorData
            visitorGeneration = nil
        } else if needsVisitorData && !signedIn {
            resolvedVisitor = try await visitor.value()
            visitorGeneration = nil
        } else {
            // Signed-in calls authenticate with cookies, skipping a serial visitor_id round-trip
            let state = await visitor.cached()
            resolvedVisitor = state.value
            visitorGeneration = state.generation
        }
        let locale = locale ?? currentLocale()
        var body = body
        var context = body["context"] as? [String: Any] ?? [:]
        context["client"] = client.context(hl: locale.hl, gl: locale.gl, visitorData: resolvedVisitor)
            .merging(context["client"] as? [String: Any] ?? [:]) { $1 }
        // Only where the cookie goes too. `player` answers a brand channel with a 401, so streams stay the login's,
        // and the channel list is the login's
        if let page = identity?.page, client.origin != nil, endpoint != "player", endpoint != "account/accounts_list" {
            context["user"] = ["onBehalfOfUser": page]
        }
        body["context"] = context
        guard JSONSerialization.isValidJSONObject(body) else {
            throw YTMError(.parse, String(localized: "The request couldn't be made."))
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.allowsConstrainedNetworkAccess = allowsConstrained
        // Skips the 2-RTT TCP and TLS handshake on cold connections to YouTube
        request.assumesHTTP3Capable = true
        let encoded = Self.encodedBody(try JSONSerialization.data(withJSONObject: body))
        request.httpBody = encoded.data
        var headers = client.headers(visitorData: resolvedVisitor)
        // A cold read picks up the visitor ID without adding it to every later reply
        headers["X-Goog-FieldMask"] = resolvedVisitor == nil ? fieldMask.map(Self.addingVisitorData(to:)) : fieldMask
        if let encoding = encoded.contentEncoding {
            headers["Content-Encoding"] = encoding
        }
        request.allHTTPHeaderFields = headers
        let counted = watched && signedIn
        // The account's cookie the latest attempt sent: only those answers are taken in.
        var sent: String?
        let (data, _) = try await HTTP.data(
            for: request, session: session, retries: retries, refusals: counted ? refusals : nil,
            // Signed per attempt: the hash carries the time, and a pause may see the cookie renewed or removed.
            sign: { request in
                sent = nil
                guard client.isWeb else { return }
                if authenticated, let identity, let origin = client.origin,
                   let account = try await auth.headers(origin: origin, for: identity) {
                    for (name, value) in account { request.setValue(value, forHTTPHeaderField: name) }
                    sent = account["Cookie"]
                } else {
                    request.setValue(Self.consentCookie, forHTTPHeaderField: "Cookie")
                }
            },
            // Whatever the status, as a browser takes them in.
            answered: { response in
                if rotatesCookies, let sent { await auth.take(response, sent: sent) }
            }
        )
        let json = try JSON(data: data)
        if watched, sent != nil, let identity, Renderers.answeredSignedOut(json) {
            try await auth.lostSignIn(for: identity)
        } else if resolvedVisitor == nil {
            await visitor.adoptIfMissing(json["responseContext", "visitorData"].string, generation: visitorGeneration)
        }
        // Only once YouTube's answered, so an offline launch can't use up the day's check, fake sessions are tests
        if client.id == ClientProfile.webRemix.id, custom == nil { RemixVersion.checkIfDue(store: store) }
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
        fieldMask: String? = nil, locale: ContentLocale? = nil, identity: GoogleAuth.Identity? = nil
    ) async throws -> JSON {
        try await post(
            endpoint, body: ["continuation": token], authenticated: authenticated,
            needsVisitorData: false, fieldMask: fieldMask, locale: locale, identity: identity
        )
    }

    func visitorData() async throws -> String {
        try await visitor.value()
    }

    func cachedVisitorData() async -> String? {
        await visitor.cachedValue()
    }

    /// Folds visitorData into the mask so a cold read learns it without asking for responseContext twice
    static func addingVisitorData(to fieldMask: String) -> String {
        if fieldMask.contains("visitorData") { return fieldMask }
        guard let tracking = fieldMask.range(of: "responseContext.serviceTrackingParams") else {
            return "responseContext.visitorData," + fieldMask
        }
        return fieldMask.replacingCharacters(in: tracking, with: "responseContext(visitorData,serviceTrackingParams)")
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

    /// Compresses larger request bodies as RFC 1952 gzip when it beats the header overhead
    static func encodedBody(_ body: Data) -> (data: Data, contentEncoding: String?) {
        guard body.count >= gzipMinimumBytes,
              let compressed = gzip(body),
              compressed.count + gzipOverheadBytes < body.count
        else { return (body, nil) }
        return (compressed, "gzip")
    }

    /// RFC 1952 gzip via Darwin zlib, returning nil if compression cannot finish cleanly
    static func gzip(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count <= 64 << 20 else { return nil }
        var stream = z_stream()
        let started = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            MAX_WBITS + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard started == Z_OK else { return nil }
        defer { _ = deflateEnd(&stream) }

        let bound = deflateBound(&stream, uLong(data.count))
        guard bound > 0, bound <= uLong(Int.max), bound <= uLong(uInt.max) else { return nil }
        var output = Data(count: max(Int(bound), 64))
        let status: Int32 = data.withUnsafeBytes { input in
            guard let inBase = input.baseAddress?.assumingMemoryBound(to: Bytef.self) else { return Z_DATA_ERROR }
            stream.next_in = UnsafeMutablePointer(mutating: inBase)
            stream.avail_in = uInt(data.count)
            return output.withUnsafeMutableBytes { out in
                guard let outBase = out.baseAddress?.assumingMemoryBound(to: Bytef.self) else { return Z_BUF_ERROR }
                stream.next_out = outBase
                stream.avail_out = uInt(out.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        let written = Int(stream.total_out)
        guard status == Z_STREAM_END, written <= output.count else { return nil }
        output.count = written
        return output
    }
}

/// Saved so a launch needs no fetch, and replaced in the background once a day old. A fresh ID only replaces the saved
/// one once it has worked where the saved one failed: both failing points at the song, not the ID.
actor VisitorData {
    private struct Saved: Codable, Sendable {
        let value: String
        let fetched: Date
    }

    private struct InFlight {
        let task: Task<Void, Never>
        let background: Bool
        var waiters: [UInt64: (continuation: CheckedContinuation<String, any Error>, foreground: Bool)]
    }

    private static let maxAge: TimeInterval = 24 * 60 * 60
    private let store: FileStore
    private let request: @Sendable (Bool) async throws -> String
    /// Checked, as it goes into a header.
    private lazy var saved: Saved? = store.load(Saved.self, from: .visitor).flatMap { Self.isUsable($0.value) ? $0 : nil }
    /// Current joinable fetch ID and all live fetches, including post-`forget` foreground ones
    private var fetchingID: UInt64?
    private var calls: [UInt64: InFlight] = [:]
    private var nextID: UInt64 = 0
    private var nextRefresh: ContinuousClock.Instant?
    /// Bumped by `forget`.
    private var generation = 0

    init(store: FileStore, request: @escaping @Sendable () async throws -> String) {
        self.store = store
        self.request = { _ in try await request() }
    }

    init(store: FileStore, request: @escaping @Sendable (Bool) async throws -> String) {
        self.store = store
        self.request = request
    }

    /// A day-old saved ID is still sent while a new one is fetched behind it, so no request waits on the refresh.
    func value() async throws -> String {
        if let value = cachedValue() { return value }
        return try await fetchAndKeep(allowsConstrained: true)
    }

    /// The saved ID if one is held, refreshing a day-old one behind it, or nil without fetching
    func cachedValue() -> String? {
        cached().value
    }

    func cached(now: ContinuousClock.Instant = .now) -> (value: String?, generation: Int) {
        guard let saved else { return (nil, generation) }
        if !Self.isFresh(saved), fetchingID == nil, nextRefresh.map({ now >= $0 }) ?? true {
            // Claim the refresh here so a burst of requests can't queue one task per shelf
            nextRefresh = now + .seconds(60)
            let expected = generation
            Task(priority: .utility) { try? await refresh(generation: expected) }
        }
        return (saved.value, generation)
    }

    /// Keeps a visitor ID harvested from a response when none is held yet
    func adoptIfMissing(_ value: String?, generation expected: Int? = nil) {
        guard saved == nil, expected == nil || expected == generation, let value, Self.isUsable(value) else { return }
        keep(value)
    }

    /// Replaces a day-old ID, a failed fetch leaves it in use.
    private func refresh(generation expected: Int) async throws {
        // Skip if sign-out or an earlier refresh already handled this ID
        guard generation == expected, let saved, !Self.isFresh(saved) else { return }
        _ = try await fetchAndKeep(allowsConstrained: false)
    }

    /// Callers sharing a fetch keep it once, none keeps one `forget` overtook.
    private func fetchAndKeep(allowsConstrained: Bool) async throws -> String {
        let generation = generation
        let value = try await fetch(allowsConstrained: allowsConstrained)
        if generation == self.generation, saved.map(Self.isFresh) != true { keep(value) }
        return value
    }

    /// The saved one if another caller has replaced `refused` already, else a new one, not kept.
    func candidate(replacing refused: String) async throws -> String {
        if let saved, saved.value != refused { return saved.value }
        return try await fetch(allowsConstrained: true)
    }

    /// Unless another caller has replaced `refused` already or `forget` dropped it.
    func adopt(_ candidate: String, replacing refused: String) {
        guard saved?.value == refused else { return }
        keep(candidate)
    }

    /// The ID belongs to the account it was sent with, cancelling background refreshes while foreground waiters finish
    func forget() {
        generation += 1
        saved = nil
        if let id = fetchingID {
            fetchingID = nil
            if let call = calls[id], call.background, !call.waiters.values.contains(where: \.foreground) {
                call.task.cancel()
                finish(id, with: .failure(CancellationError()))
            }
        }
        nextRefresh = nil
        store.remove(.visitor)
    }

    private func fetch(allowsConstrained: Bool) async throws -> String {
        try Task.checkCancellation()
        let expected = generation
        let callID: UInt64
        let isBackground: Bool
        if let currentID = fetchingID, let current = calls[currentID] {
            callID = currentID
            isBackground = current.background
        } else {
            callID = nextID
            nextID += 1
            isBackground = !allowsConstrained
            let request = request
            let task = Task {
                let result: Result<String, any Error>
                do {
                    result = .success(try await request(allowsConstrained))
                } catch {
                    result = .failure(error)
                }
                finish(callID, with: result)
            }
            calls[callID] = InFlight(task: task, background: isBackground, waiters: [:])
            fetchingID = callID
        }
        do {
            return try await wait(on: callID, foreground: allowsConstrained)
        } catch let error as YTMError where isBackground && allowsConstrained && error.constrained {
            // A user request can go ahead on a link the background refresh couldn't use
            try Task.checkCancellation()
            guard expected == generation else { throw CancellationError() }
            if fetchingID == callID { fetchingID = nil }
            return try await fetch(allowsConstrained: true)
        }
    }

    private func wait(on callID: UInt64, foreground: Bool) async throws -> String {
        let waiterID = nextID
        nextID += 1
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Still on the actor, so neither finish nor leave can run before registration
                guard calls[callID] != nil else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                calls[callID]?.waiters[waiterID] = (continuation, foreground)
            }
        } onCancel: {
            Task { await self.leave(callID, waiter: waiterID) }
        }
    }

    private func finish(_ callID: UInt64, with result: Result<String, any Error>) {
        if fetchingID == callID { fetchingID = nil }
        guard let call = calls.removeValue(forKey: callID) else { return }
        for waiter in call.waiters.values { waiter.continuation.resume(with: result) }
    }

    private func leave(_ callID: UInt64, waiter waiterID: UInt64) {
        guard let waiter = calls[callID]?.waiters.removeValue(forKey: waiterID) else { return }
        waiter.continuation.resume(throwing: CancellationError())
        if let call = calls[callID],
           call.waiters.isEmpty || (callID != fetchingID && call.background && !call.waiters.values.contains(where: \.foreground)) {
            call.task.cancel()
            finish(callID, with: .failure(CancellationError()))
        }
    }

    private func keep(_ value: String) {
        let saved = Saved(value: value, fetched: .now)
        self.saved = saved
        nextRefresh = nil
        store.save(saved, to: .visitor)
    }

    /// Under a day old, a date ahead of the clock counts as stale
    private static func isFresh(_ saved: Saved) -> Bool {
        (0..<maxAge).contains(-saved.fetched.timeIntervalSinceNow)
    }

    /// Builds the masked `visitor_id` POST so YouTube only returns `responseContext.visitorData`
    static func visitorRequest(allowsConstrained: Bool = true) throws -> URLRequest {
        let client = ClientProfile.webRemix
        guard let url = client.url("visitor_id") else {
            throw YTMError(.parse, String(localized: "The request couldn't be made."))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.assumesHTTP3Capable = true
        request.allowsConstrainedNetworkAccess = allowsConstrained
        request.allowsExpensiveNetworkAccess = allowsConstrained
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "context": ["client": ["clientName": client.name, "clientVersion": client.version]],
        ])
        request.allHTTPHeaderFields = client.headers(visitorData: nil).merging([
            "Cookie": InnerTube.consentCookie,
            "X-Goog-FieldMask": "responseContext.visitorData",
        ]) { $1 }
        return request
    }

    /// The signed-out music.youtube.com page, as a browser asks for it
    static func homePage(allowsConstrained: Bool = true) throws -> URLRequest {
        guard let home = URL(string: "https://music.youtube.com/") else {
            throw YTMError(.parse, String(localized: "The request couldn't be made."))
        }
        var request = URLRequest(url: home)
        request.assumesHTTP3Capable = true
        request.allowsConstrainedNetworkAccess = allowsConstrained
        request.allowsExpensiveNetworkAccess = allowsConstrained
        request.allHTTPHeaderFields = ["User-Agent": ClientProfile.webRemix.userAgent, "Cookie": InnerTube.consentCookie]
        return request
    }

    /// Falls back to the home page when the endpoint answers in another shape, a refusal fails at once as the page on
    /// the same host would be refused too. The page also answers the day's client version check.
    static func request(store: FileStore, allowsConstrained: Bool, session: URLSession) async throws -> String {
        let request = try visitorRequest(allowsConstrained: allowsConstrained)
        let (data, _) = try await HTTP.data(for: request, session: session)
        if let value = try? JSON(data: data)["responseContext", "visitorData"].string, isUsable(value) {
            return value
        }

        let page = try await HTTP.chunks(
            for: homePage(allowsConstrained: allowsConstrained), session: session, limit: RemixVersion.pageLimit
        )
        let details = try await pageDetails(in: page)
        RemixVersion.learn(details.version, store: store)
        guard let value = details.visitor else {
            throw YTMError(.parse, String(localized: "YouTube didn't give the app a visitor ID."))
        }
        return value
    }

    private static let marker = Array(#""visitorData":""#.utf8)
    private static let maxLength = 4 << 10

    /// Both values usually sit in the head, and the overlap catches a field split across chunks
    static func pageDetails<Chunks: AsyncSequence>(
        in chunks: Chunks
    ) async throws -> (visitor: String?, version: String?) where Chunks.Element == Data {
        var visitor: String?
        var version: String?
        _ = try await MotionLookup.scan(
            chunks, overlap: marker.count + maxLength, limit: RemixVersion.pageLimit
        ) { bytes, _ -> Bool? in
            if version == nil { version = RemixVersion.find(in: bytes) }
            if visitor == nil, let start = bytes.firstRange(of: marker)?.upperBound,
               let end = bytes[start...].prefix(maxLength + 1).firstIndex(of: UInt8(ascii: "\"")) {
                let value = String(decoding: bytes[start..<end], as: UTF8.self)
                if isUsable(value) { visitor = value }
            }
            return visitor != nil && version != nil ? true : nil
        }
        return (visitor, version)
    }

    /// Sent as a header with every request, so it must be base64url and percent escapes only.
    private static func isUsable(_ value: String) -> Bool {
        (1...maxLength).contains(value.utf8.count) && value.utf8.allSatisfy { b in
            (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57)
                || b == UInt8(ascii: "_") || b == UInt8(ascii: "-") || b == UInt8(ascii: "%") || b == UInt8(ascii: "=")
        }
    }
}
