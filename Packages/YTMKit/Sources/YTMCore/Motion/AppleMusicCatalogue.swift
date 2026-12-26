import Foundation
import os

/// Apple Music's catalogue, read as its web player reads it, with the token shipped in that player's script.
actor AppleMusicCatalogue {
    /// Shipped to every visitor of music.apple.com, so no secret, but never logged all the same.
    struct Token: Sendable {
        let jwt: String
        let expires: Date
        /// When it was read from Apple's script; nil for the last launch's file.
        var fetched: ContinuousClock.Instant?
    }

    /// How long Apple is left alone after its script held no token, as each try costs the player script, also how
    /// long a token counts as fresh, so a refusal of it is final
    private static let backoff: Duration = .seconds(10 * 60)
    /// Safety caps when streaming Apple's page and player script
    private static let pageLimit = 4 << 20
    private static let scriptLimit = 8 << 20
    private static let scriptPathOverlap = 256
    private static let tokenOverlap = 2 << 10
    private static let scriptPrefix = Array("\"/assets/index".utf8)
    private static let jsSuffix = Array(".js".utf8)
    private static let legacyMarker = Array("legacy".utf8)
    private static let jwtMarker = Array("eyJ".utf8)

    private let storefront: String
    /// Kept in durable storage across launches so Caches purging doesn't force a 3.3 MB script re-download
    private let tokenFile: URL
    /// Legacy Caches path migrated once if present
    private let legacyTokenFile: URL?
    private var token: Token?
    let tokenFetches = Joined<Bool, Token>()
    private var failed: ContinuousClock.Instant?
    /// Apple refused a token fresh from its own script, so it isn't asked again this launch.
    private var withdrawn = false

    init(storefront: String, tokenFile: URL, legacyTokenFile: URL? = nil) {
        self.storefront = storefront
        self.tokenFile = tokenFile
        self.legacyTokenFile = legacyTokenFile
    }

    /// The album's moving covers by shape: empty when Apple has none that surely match, nil when it couldn't be asked.
    func covers(album: String, artist: String, cellular: Bool) async -> [MotionShape: MotionCover]? {
        do {
            return try await authorised(cellular: cellular) { jwt in
                // Only what the match reads: a quarter of the answer.
                let request = try Self.request("\(storefront)/search", [
                    "term": "\(artist) \(album)",
                    "types": "albums",
                    "limit": "5",
                    "extend": "editorialVideo",
                    "fields[albums]": "name,artistName,editorialVideo",
                ], jwt: jwt, cellular: cellular)
                let data = try await ThirdParty.shared.data(for: request)
                return Self.covers(in: try JSON(data: data)["results", "albums", "data"].array, album: album, artist: artist)
            }
        } catch is CancellationError {
            return nil
        } catch {
            Logger.motion.error("Apple Music's search failed: \(sentence(for: error), privacy: .public)")
            return nil
        }
    }

    /// `work` with the player's token, run once more when Apple refuses a kept one, nil when it can't be had
    func authorised<T>(cellular: Bool, asked: Bool = false, _ work: (String) async throws -> T) async throws -> T? {
        for attempt in 0..<2 {
            guard let token = await bearer(cellular: cellular, asked: asked), !Task.isCancelled else { return nil }
            do {
                return try await work(token.jwt)
            } catch let error as YTMError where error.status == 401 {
                // A token kept a while may have been withdrawn, so the script's current one is tried; a fresh one
                // refused is final.
                refuse(token.jwt)
                guard attempt == 0, token.fetched.map({ .now - $0 > Self.backoff }) ?? true else {
                    withdrawn = true
                    break
                }
            }
        }
        Logger.motion.error("Apple Music refused its web player's token.")
        return nil
    }

    /// The album whose name and artist surely match, first among those with a moving cover: a wrong cover is worse
    /// than none, so nothing looser is tried.
    static func covers(in albums: [JSON], album: String, artist: String) -> [MotionShape: MotionCover] {
        let album = MotionLookup.album(album)
        let artist = MotionLookup.normalised(artist)
        // An artist of only symbols would match every other such artist
        guard !album.isEmpty, !artist.isEmpty else { return [:] }
        for item in albums {
            let attributes = item["attributes"]
            guard let name = attributes["name"].string, MotionLookup.album(name) == album,
                  let by = attributes["artistName"].string, MotionLookup.credits(by).contains(artist)
            else { continue }
            var covers: [MotionShape: MotionCover] = [:]
            for shape in MotionShape.allCases {
                let cover = attributes["editorialVideo", shape.editorialKey]
                if let video = cover["video"].string.flatMap(URL.init(string:)), HTTP.isAllowed(video) {
                    covers[shape] = MotionCover(video: video, still: cover["previewFrame", "url"].string.flatMap(shape.still))
                }
            }
            if !covers.isEmpty { return covers }
        }
        return [:]
    }

    static func request(
        _ path: String, _ items: KeyValuePairs<String, String?>, jwt: String, cellular: Bool, constrained: Bool = false
    ) throws -> URLRequest {
        guard let url = LyricsSite.url("amp-api.music.apple.com", "/v1/catalog/\(path)", items) else { throw YTMError.unsendable }
        var request = MotionLookup.request(url, cellular: cellular, constrained: constrained)
        request.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization")
        // Apple refuses the token from anywhere but its own player.
        request.setValue("https://music.apple.com", forHTTPHeaderField: "Origin")
        return request
    }

    // MARK: - Token

    /// One fetch shared by every search waiting, cancelled with the last waiter, and none while backing off unless
    /// the user `asked`, which Low Data Mode carries too
    func bearer(
        cellular: Bool, asked: Bool = false,
        fetch: (@Sendable (Bool) async throws -> Token)? = nil
    ) async -> Token? {
        guard !Task.isCancelled else { return nil }
        if let token = validToken() { return token }
        guard !isResting(asked: asked) else { return nil }
        // Cellular callers join an active Wi-Fi fetch first and fall back to cellular if it fails
        if cellular {
            if let joined = try? await tokenFetches.runningValue(for: false) { return joined }
            // The Wi-Fi fetch may have landed or failed while we waited
            if let token = validToken() { return token }
            guard !Task.isCancelled, !isResting(asked: asked) else { return nil }
        }
        let load: @Sendable (Bool) async throws -> Token = fetch ?? { [storefront, tokenFile, legacyTokenFile] allowCellular in
            try await Self.fetchToken(
                storefront: storefront, savedAt: tokenFile, legacyFile: legacyTokenFile, cellular: allowCellular,
                constrained: asked
            )
        }
        return try? await tokenFetches.value(for: cellular) { [self] in
            if let existing = await self.validToken() { return existing }
            do {
                let fresh = try await load(cellular)
                await self.recordToken(fresh)
                return fresh
            } catch {
                await self.recordTokenFailure(error)
                throw error
            }
        }
    }

    /// Refused for the launch, or backing off after a failed fetch unless the user `asked`
    private func isResting(asked: Bool) -> Bool {
        withdrawn || (!asked && failed.map { ContinuousClock.now - $0 < Self.backoff } == true)
    }

    private func validToken() -> Token? {
        token.flatMap { $0.expires > .now ? $0 : nil }
    }

    private func recordToken(_ fresh: Token) {
        token = fresh
        failed = nil
    }

    private func recordTokenFailure(_ error: any Error) {
        guard !(error is CancellationError), validToken() == nil else { return }
        token = nil
        Logger.motion.error("Apple Music's token couldn't be had: \(sentence(for: error), privacy: .public)")
        if Self.shouldBackOff(after: error) { failed = .now }
    }

    /// Back off on parse, mid-request and non-429 server errors, never local offline or rate-limit holds
    static func shouldBackOff(after error: any Error) -> Bool {
        if let error = error as? YTMError, error.kind == .parse { return true }
        return MotionLookup.shouldBackOffNetwork(after: error)
    }

    /// Unless a fresher token has replaced it since.
    private func refuse(_ jwt: String) {
        guard token?.jwt == jwt else { return }
        token = nil
        try? FileManager.default.removeItem(at: tokenFile)
        if let legacyTokenFile { try? FileManager.default.removeItem(at: legacyTokenFile) }
    }

    /// The saved token while it lasts, else the one in the web player's script, which its page names
    @concurrent
    private static func fetchToken(
        storefront: String, savedAt file: URL, legacyFile: URL?, cellular: Bool, constrained: Bool
    ) async throws -> Token {
        if let saved = loadSavedToken(from: file, legacyFile: legacyFile) { return saved }
        guard let page = URL(string: "https://music.apple.com/\(storefront)/new") else {
            throw YTMError(.parse, "Apple Music's address couldn't be made.")
        }
        let path = try await scriptPath(in: try await MotionLookup.chunks(page, cellular: cellular, constrained: constrained))
        guard let path, let script = URL(string: "https://music.apple.com" + path), HTTP.isAllowed(script) else {
            throw YTMError(.parse, "Apple Music's player script wasn't found.")
        }
        let chunks = try await MotionLookup.chunks(script, cellular: cellular, constrained: constrained)
        guard var token = try await webPlayToken(in: chunks) else {
            throw YTMError(.parse, "Apple Music's player script held no token.")
        }
        if file.save(Data(token.jwt.utf8), log: .motion) { file.excludeFromBackups() }
        if let legacyFile { try? FileManager.default.removeItem(at: legacyFile) }
        token.fetched = .now
        return token
    }

    /// Reads the durable token file, migrating a valid legacy copy from Caches once if found
    static func loadSavedToken(from file: URL, legacyFile: URL?) -> Token? {
        MotionLookup.loadMigrating(from: file, legacyFile: legacyFile) { data in
            guard let jwt = String(data: data, encoding: .utf8),
                  let expires = webPlayExpiry(jwt), expires > .now
            else { return nil }
            return Token(jwt: jwt, expires: expires)
        }
    }

    /// Streams the page and stops as soon as the module script's path appears
    static func scriptPath<Chunks: AsyncSequence>(
        in chunks: Chunks, limit: Int = pageLimit
    ) async throws -> String? where Chunks.Element == Data {
        try await MotionLookup.scan(chunks, overlap: scriptPathOverlap, limit: limit) { window, isFinal in
            scriptPath(in: window[...], isFinal: isFinal)
        }
    }

    /// The player's module script, the legacy one for old browsers is passed over
    private static func scriptPath<Bytes: RandomAccessCollection<UInt8>>(in html: Bytes, isFinal: Bool) -> String?
    where Bytes.SubSequence == Bytes {
        var rest = html
        let quote = UInt8(ascii: "\"")
        while let prefix = rest.firstRange(of: scriptPrefix) {
            let path = rest[rest.index(after: prefix.lowerBound)...].prefix { $0 != quote }
            // Wait for the closing quote while streaming so a chunk cut after `.js` can't match `.js.map`
            let closed = path.endIndex < rest.endIndex
            if closed || isFinal, path.suffix(jsSuffix.count).elementsEqual(jsSuffix), path.firstRange(of: legacyMarker) == nil {
                return String(decoding: path, as: UTF8.self)
            }
            rest = rest[path.endIndex...]
        }
        return nil
    }

    /// Streams the player script and stops on the first `AMPWebPlay` token
    static func webPlayToken<Chunks: AsyncSequence>(in chunks: Chunks) async throws -> Token? where Chunks.Element == Data {
        try await MotionLookup.scan(chunks, overlap: tokenOverlap, limit: scriptLimit) { window, isFinal in
            webPlayToken(in: window[...], isFinal: isFinal)
        }
    }

    /// The script holds several tokens, as `eyJ…` header.payload.signature, Apple's catalogue takes only the web
    /// player's
    private static func webPlayToken<Bytes: RandomAccessCollection<UInt8>>(in script: Bytes, isFinal: Bool) -> Token?
    where Bytes.SubSequence == Bytes {
        var rest = script
        while let start = rest.firstRange(of: jwtMarker)?.lowerBound {
            let jwt = rest[start...].prefix(while: isTokenByte)
            // Require a terminating byte while streaming so a signature split across chunks isn't accepted early
            if jwt.endIndex < rest.endIndex || isFinal {
                let text = String(decoding: jwt, as: UTF8.self)
                if let expires = webPlayExpiry(text) { return Token(jwt: text, expires: expires) }
            }
            rest = rest[jwt.endIndex...]
        }
        return nil
    }

    /// When the web player's token lapses, from its payload, nil for any other token
    static func webPlayExpiry(_ jwt: String) -> Date? {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let data = Data(base64URLEncoded: parts[1]), let claims = try? JSON(data: data),
              claims["iss"].string == "AMPWebPlay", let expires = claims["exp"].double
        else { return nil }
        return Date(timeIntervalSince1970: expires)
    }

    private static func isTokenByte(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
            || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_") || byte == UInt8(ascii: ".")
    }
}

extension MotionShape {
    /// The key of the shape's clip in an album's `editorialVideo`.
    var editorialKey: String {
        switch self {
        case .square: "motionDetailSquare"
        case .tall: "motionDetailTall"
        }
    }

    /// Apple's still from its address template, compact WebP while keeping exact 3:4 or 1:1 aspect ratio
    func still(_ template: String) -> URL? {
        let size = self == .tall ? "480x640" : "480x480"
        let address = template.replacingOccurrences(of: "{w}x{h}", with: size)
            .replacingOccurrences(of: "{c}", with: "bb").replacingOccurrences(of: "{f}", with: "webp")
        return URL(string: address).flatMap { HTTP.isAllowed($0) ? $0 : nil }
    }
}
