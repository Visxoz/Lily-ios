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
    /// Asked again after a lost connection. Anything else may be an edit YouTube made before the drop, so is sent once
    private static let reads: Set = [
        "browse", "next", "search", "player",
        "music/get_queue", "music/get_search_suggestions", "playlist/get_add_to_playlist",
    ]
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
        retries: Int = InnerTube.retries, allowsConstrained: Bool = true, watchesSession: Bool = true,
        fieldMask: String? = nil, locale: ContentLocale? = nil, identity expected: GoogleAuth.Identity? = nil
    ) async throws -> JSON {
        try Task.checkCancellation()
        if endpoint == "search", let query = body["query"] as? String, JamInvite.isPrivateText(query) {
            throw YTMError.unreadable
        }
        guard let url = client.url(endpoint) else {
            throw YTMError.unsendable
        }
        if client.id == ClientProfile.webRemix.id { RemixVersion.seedIfNeeded(store: store) }
        let accountWeb = client.isWeb && authenticated && client.origin != nil
        let watched = watchesSession && accountWeb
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
        var context = ["client": client.context(hl: locale.hl, gl: locale.gl, visitorData: resolvedVisitor)]
        // Only where the cookie goes too. `player` answers a brand channel with a 401, so streams stay the login's,
        // and the channel list is the login's
        if let page = identity?.page, client.origin != nil, endpoint != "player", endpoint != "account/accounts_list" {
            context["user"] = ["onBehalfOfUser": page]
        }
        body["context"] = context
        guard JSONSerialization.isValidJSONObject(body) else {
            throw YTMError.unsendable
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
            for: request, session: session, retries: retries, retriesLost: Self.reads.contains(endpoint),
            refusals: counted ? refusals : nil,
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
                if accountWeb, let sent { await auth.take(response, sent: sent) }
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
        guard data.count <= 64 << 20 else { return nil }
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

        var output = Data(count: Int(deflateBound(&stream, uLong(data.count))))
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
        guard status == Z_STREAM_END else { return nil }
        output.count = Int(stream.total_out)
        return output
    }
}
