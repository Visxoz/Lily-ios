import CryptoKit
import Foundation
import os

/// Spotify's Canvas, the looping clip behind a song, read as its web player reads it with the user's session cookie.
actor SpotifyCanvas {
    /// What the web player's script holds, the newest key its token codes are made with and its queries' hashes
    struct Config: Codable, Equatable, Sendable {
        let version: Int
        let secret: String
        let search: String
        /// Playlist import's, nil in a config kept from before or a script without them
        var library: String?
        var playlist: String?
        var liked: String?
    }

    struct Token: Sendable {
        let bearer: String
        let expires: Date
    }

    struct Session: Sendable {
        let config: Config
        let token: Token
    }

    /// Where Spotify may be asked, signing in and import on any network as the user asked, Canvas on the setting's
    /// networks and never in Low Data Mode
    enum Networks: Equatable, Sendable {
        case asked
        case canvas(cellular: Bool)

        var cellular: Bool { if case .canvas(let cellular) = self { cellular } else { true } }
        var constrained: Bool { self == .asked }
    }

    /// A song as Spotify's search answers it.
    struct Candidate: Sendable {
        let uri: String
        let name: String
        let artists: [String]
        let album: String?
        let seconds: Double?
    }

    private static let keychainKey = "spotify"
    /// How long Spotify's 4.6 MB script is left alone once read, found or not, so a refusal soon after is final.
    private static let backoff: Duration = .seconds(10 * 60)
    private static let notSession = YTMError(.notSignedIn, String(localized: "Spotify didn't sign you in: try again."))
    private static let moved = YTMError(.parse, String(localized: "Spotify's web player has changed."))
    private static let unread = YTMError(.parse, String(localized: "Spotify's player script held no key."))

    /// Kept in durable storage across launches so Caches purging doesn't force a 4.6 MB script re-download
    private let configFile: URL
    /// Legacy Caches path migrated once if present
    private let legacyConfigFile: URL?
    /// Read lazily, on this actor rather than whichever thread made the instance.
    private lazy var cookie: String? = Keychain.data(for: Self.keychainKey).map { String(decoding: $0, as: UTF8.self) }
    private var config: Config?
    private var scraped: ContinuousClock.Instant?
    /// When the script last held no key, kept apart as the key then in use isn't fresh.
    private var failed: ContinuousClock.Instant?
    /// Backoff for network or server errors during script scrapes, separate from `failed` so it never marks withdrawn
    private var networkFailed: (at: ContinuousClock.Instant, error: YTMError)?
    private var token: Token?
    private var minting: Task<Session, any Error>?
    /// Spotify refused what was fresh from its script, so it isn't asked again until sign-in or relaunch.
    private var withdrawn = false

    init(configFile: URL, legacyConfigFile: URL? = nil) {
        self.configFile = configFile
        self.legacyConfigFile = legacyConfigFile
    }

    var isSignedIn: Bool { cookie != nil }

    /// Keeps the `sp_dc` cookie once Spotify mints a signed-in token with it.
    func signIn(cookie text: String) async throws {
        var cookie = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cookie.hasPrefix("sp_dc=") { cookie.removeFirst(6) }
        // It goes into a header, so nothing that could end or split one.
        guard !cookie.isEmpty, cookie.unicodeScalars.allSatisfy({ (0x21..<0x7f).contains($0.value) && $0 != ";" && $0 != "," })
        else { throw YTMError(.notSignedIn, String(localized: "That isn't an sp_dc cookie.")) }
        let session = try await mint(cookie: cookie, stale: nil, networks: .asked)
        self.cookie = cookie
        token = session.token
        minting = nil
        withdrawn = false
        failed = nil
        networkFailed = nil
        Keychain.set(Data(cookie.utf8), for: Self.keychainKey)
    }

    func signOut() {
        cookie = nil
        token = nil
        minting = nil
        Keychain.set(nil, for: Self.keychainKey)
    }

    /// The song's Canvas under `.tall`: empty when Spotify surely has none, nil when it couldn't be asked.
    func covers(title: String, artists: [String], album: String?, duration: Int?, cellular: Bool) async -> [MotionShape: MotionCover]? {
        guard cookie != nil, !withdrawn else { return nil }
        guard let artist = artists.first else { return [:] }
        do {
            let networks = Networks.canvas(cellular: cellular)
            return try await signedIn(networks) { (session: Session) async throws -> [MotionShape: MotionCover] in
                let found = try await Self.search("\(title) \(artist)", session: session, networks: networks)
                let uris = Self.matches(found, title: title, artist: artist, album: album, duration: duration)
                if uris.isEmpty { return [:] }
                return try await Self.canvas(for: uris, bearer: session.token.bearer, networks: networks).map { [.tall: $0] } ?? [:]
            }
        } catch let error as YTMError where error == Self.notSession {
            Logger.motion.error("Spotify's cookie no longer signs in.")
            return nil
        } catch {
            // Refused fresh, or a script without a key: it would fail again this launch.
            if let error = error as? YTMError, error.kind == .refused || error.status == 401 || [Self.moved, Self.unread].contains(error) {
                withdrawn = true
            }
            Logger.motion.error("Spotify's Canvas couldn't be had: \(sentence(for: error), privacy: .public)")
            return nil
        }
    }

    /// `work` run again once with a fresh token or script when Spotify refuses the one it had, signed out when the
    /// cookie no longer signs in
    func signedIn<T>(
        _ networks: Networks, stale: Config? = nil, retrying: Bool = true, _ work: (Session) async throws -> T
    ) async throws -> T {
        let used = cookie
        var asked: Session?
        do {
            let session = try await session(networks, stale: stale)
            asked = session
            return try await work(session)
        } catch let error as YTMError where error == Self.notSession {
            // Unless signed in again since.
            if cookie == used { signOut() }
            throw error
        } catch let error as YTMError where retrying && error == Self.moved {
            do {
                return try await signedIn(networks, stale: asked?.config, retrying: false, work)
            } catch let again as YTMError where again == Self.unread {
                // No newer script to try means the query itself moved
                throw Self.moved
            }
        } catch let error as YTMError where retrying && error.kind == .http && error.status == 401 {
            // A token can lapse before its time, so a fresh one is tried.
            if let asked, token?.bearer == asked.token.bearer { token = nil }
            return try await signedIn(networks, stale: stale, retrying: false, work)
        }
    }

    // MARK: - Token

    /// One mint shared by every caller waiting, `stale` a config Spotify's queries no longer take
    private func session(_ networks: Networks, stale: Config?) async throws -> Session {
        if let config, config != stale, let token, token.expires > .now { return Session(config: config, token: token) }
        guard let cookie else { throw YTMError(.notSignedIn, String(localized: "Spotify isn't signed in.")) }
        // A caller with a stale config mints its own, as one under way may keep that config.
        // So does an import, as one under way may refuse the network it is allowed
        let task = (stale == nil && networks != .asked ? minting : nil) ?? Task {
            try await self.mint(cookie: cookie, stale: stale, networks: networks)
        }
        minting = task
        let result = await task.result
        // Unless signed out or in again since.
        if minting == task {
            minting = nil
            if self.cookie == cookie, case .success(let session) = result { token = session.token }
        }
        return try result.get()
    }

    private func mint(cookie: String, stale: Config?, networks: Networks) async throws -> Session {
        guard var config = try await self.config(networks, replacing: stale) else { throw Self.unread }
        while true {
            do {
                return Session(config: config, token: try await Self.token(cookie: cookie, config: config, networks: networks))
            } catch let error as YTMError where [400, 401, 403].contains(error.status) {
                // A code refused may mean Spotify moved to a newer key, so its script is read again, once.
                guard let fresh = try await self.config(networks, replacing: config) else {
                    // Refused with a key fresh from the script: an unauthorised one means the cookie no longer
                    // signs in.
                    if error.status == 401 { throw Self.notSession }
                    throw YTMError(.refused, String(localized: "Spotify refused its web player's key."), status: error.status)
                }
                config = fresh
            }
        }
    }

    /// The config in use unless `stale`, else last launch's, else the script's; nil when the script was just read.
    private func config(_ networks: Networks, replacing stale: Config?) async throws -> Config? {
        if let config, config != stale { return config }
        if config == nil, let saved = await Self.load(configFile, legacyFile: legacyConfigFile), saved != stale {
            config = saved
            return saved
        }
        if let scraped, .now - scraped < Self.backoff { return nil }
        if let failed, .now - failed < Self.backoff { throw Self.unread }
        if networks != .asked, let networkFailed, .now - networkFailed.at < Self.backoff { throw networkFailed.error }
        do {
            let fresh = try await Self.scrape(savingTo: configFile, legacyFile: legacyConfigFile, networks: networks)
            scraped = .now
            failed = nil
            networkFailed = nil
            config = fresh
            return fresh
        } catch let error as YTMError {
            // Back off on parse, mid-request and non-429 server errors so a flaky link won't keep pulling the 4.6 MB script
            if error.kind == .parse {
                failed = .now
            } else if Self.shouldBackOffNetwork(after: error) {
                networkFailed = (at: .now, error: error)
            }
            throw error
        }
    }

    /// Back off on mid-request and non-429 server errors, never local offline or rate-limit holds
    static func shouldBackOffNetwork(after error: any Error) -> Bool {
        MotionLookup.shouldBackOffNetwork(after: error)
    }

    /// Reads the durable config file, migrating a valid legacy copy from Caches once if found
    @concurrent
    static func load(_ file: URL, legacyFile: URL? = nil) async -> Config? {
        MotionLookup.loadMigrating(from: file, legacyFile: legacyFile) { data in
            try? JSONDecoder().decode(Config.self, from: data)
        }
    }

    @concurrent
    private static func scrape(savingTo file: URL, legacyFile: URL?, networks: Networks) async throws -> Config {
        let pageRequest = try request("https://open.spotify.com/", networks)
        // Reuses `HTTP.api`'s TLS connection to `open.spotify.com` with `/api/token`
        let script = try await scriptURL(in: try await ThirdParty.shared.chunks(for: pageRequest, session: HTTP.api))
        guard let script else {
            throw YTMError(.parse, String(localized: "Spotify's player script wasn't found."))
        }
        // Download the full player script since config needs the highest version and all query hashes
        let source = try await MotionLookup.fetch(
            script, cellular: networks.cellular, constrained: networks.constrained, session: HTTP.clips
        )
        guard let config = config(inScript: source) else { throw unread }
        if let data = try? JSONEncoder().encode(config), file.save(data, log: .motion) {
            file.excludeFromBackups()
            if let legacyFile { try? FileManager.default.removeItem(at: legacyFile) }
        }
        return config
    }

    @concurrent
    private static func token(cookie: String, config: Config, networks: Networks) async throws -> Token {
        let code = totp(key: key(fromSecret: config.secret), at: .now)
        var request = try request(
            "https://open.spotify.com/api/token?reason=init&productType=web-player&totp=\(code)&totpServer=\(code)&totpVer=\(config.version)",
            networks
        )
        request.setValue("sp_dc=\(cookie)", forHTTPHeaderField: "Cookie")
        let answer = try JSON(data: try await ThirdParty.shared.data(for: request))
        if answer["isAnonymous"].bool == true { throw notSession }
        guard let bearer = answer["accessToken"].string, let expires = answer["accessTokenExpirationTimestampMs"].double else {
            throw YTMError(.parse, String(localized: "Spotify's token answer couldn't be read."))
        }
        // Dropped a minute early, so none lapses mid-request.
        return Token(bearer: bearer, expires: Date(timeIntervalSince1970: expires / 1000 - 60))
    }

    // MARK: - Search and Canvas

    @concurrent
    private static func search(_ query: String, session: Session, networks: Networks) async throws -> [Candidate] {
        let variables: [String: Any] = [
            "query": query, "limit": 5, "numberOfTopResults": 6, "offset": 0, "includeAuthors": false,
            "includeEpisodeContentRatingsV2": false,
        ]
        let answer = try await pathfinder("searchSuggestions", hash: session.config.search, variables, session: session, networks: networks)
        guard let found = candidates(in: answer) else { throw YTMError(.parse, "Spotify's search answer couldn't be read.") }
        return found
    }

    /// A persisted query, `moved` once Spotify no longer knows its hash or the script had none
    @concurrent
    static func pathfinder(
        _ operation: String, hash: String?, _ variables: [String: Any], session: Session, networks: Networks
    ) async throws -> JSON {
        guard let hash else { throw moved }
        let body: [String: Any] = [
            "operationName": operation,
            "variables": variables,
            "extensions": ["persistedQuery": ["version": 1, "sha256Hash": hash]],
        ]
        var request = try request(
            "https://api-partner.spotify.com/pathfinder/v2/query", networks, bearer: session.token.bearer
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("WebPlayer", forHTTPHeaderField: "App-Platform")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data
        do {
            data = try await ThirdParty.shared.data(for: request)
        } catch let error as YTMError where error.status == 400 || error.status == 412 {
            // Spotify answers a hash it no longer knows with 412 "Invalid query hash".
            throw moved
        }
        let answer = try JSON(data: data)
        if answer["errors"].array.contains(where: { $0["message"].string?.contains("PersistedQueryNotFound") == true }) {
            throw moved
        }
        return answer
    }

    /// The tracks among the top results; nil for an answer in another shape, so it isn't taken for none.
    static func candidates(in answer: JSON) -> [Candidate]? {
        let items = answer["data", "searchV2", "topResultsV2", "itemsV2"]
        guard items.isArray else { return nil }
        return items.array.compactMap { item in
            let track = item["item", "data"]
            guard track["__typename"].string == "Track", let uri = track["uri"].string, let name = track["name"].string else {
                return nil
            }
            return Candidate(
                uri: uri, name: name, artists: track["artists", "items"].array.compactMap { $0["profile", "name"].string },
                album: track["albumOfTrack", "name"].string,
                seconds: track["duration", "totalMilliseconds"].double.map { $0 / 1000 }
            )
        }
    }

    /// The tracks that surely are the song, its album's first: a wrong Canvas is worse than none.
    static func matches(_ candidates: [Candidate], title: String, artist: String, album: String?, duration: Int?) -> [String] {
        // Spotify repeats a track at times
        var seen = Set<String>()
        return MotionLookup.sure(candidates, title: title, artist: artist, album: album, duration: duration) {
            ($0.name, $0.artists, $0.album, $0.seconds)
        }.map(\.uri).filter { seen.insert($0).inserted }
    }

    /// One request for every match; the first of them, in order, with a looping video.
    @concurrent
    private static func canvas(for uris: [String], bearer: String, networks: Networks) async throws -> MotionCover? {
        var request = try request("https://spclient.wg.spotify.com/canvaz-cache/v0/canvases", networks, bearer: bearer)
        request.httpMethod = "POST"
        request.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
        request.setValue("application/protobuf", forHTTPHeaderField: "Accept")
        request.httpBody = canvasRequest(uris)
        guard let canvases = canvases(in: try await ThirdParty.shared.data(for: request)) else {
            throw YTMError(.parse, "Spotify's Canvas answer couldn't be read.")
        }
        return uris.lazy.compactMap { canvases[$0] }.first
    }

    static func request(_ address: String, _ networks: Networks, bearer: String? = nil) throws -> URLRequest {
        guard let url = URL(string: address) else { throw YTMError(.parse, String(localized: "Spotify's address couldn't be made.")) }
        var request = MotionLookup.request(url, cellular: networks.cellular, constrained: networks.constrained)
        request.setValue(Browser.userAgent, forHTTPHeaderField: "User-Agent")
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        return request
    }
}

// MARK: - Codes and protobuf

extension SpotifyCanvas {
    /// As the web player derives it: each character's code XOR a rolling 9 to 41, written out in decimal.
    static func key(fromSecret secret: String) -> Data {
        Data(secret.utf16.enumerated().map { String($0.element ^ UInt16($0.offset % 33 + 9)) }.joined().utf8)
    }

    /// RFC 6238 with SHA-1, 30 s steps and six digits.
    static func totp(key: Data, at date: Date) -> String {
        let counter = withUnsafeBytes(of: UInt64(max(date.timeIntervalSince1970, 0) / 30).bigEndian) { Data($0) }
        let mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: counter, using: SymmetricKey(data: key)))
        // SHA-1 is 20 bytes, so the offset's four bytes are always within.
        let offset = Int(mac[mac.count - 1] & 0x0f)
        let code = mac[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) } & 0x7fff_ffff
        let digits = String(code % 1_000_000)
        return String(repeating: "0", count: 6 - digits.count) + digits
    }

    /// `EntityCanvazRequest`: an `Entity { entity_uri = 1 }` in field 1 for each track.
    static func canvasRequest(_ uris: [String]) -> Data {
        uris.reduce(into: Data()) { body, uri in body += Protobuf.field(1, Protobuf.field(1, Data(uri.utf8))) }
    }

    /// `EntityCanvazResponse`'s looping videos by track; nil when it isn't protobuf. Spotify's 9:16 stills are passed
    /// over, as the still is made from the clip once cropped to 3:4.
    static func canvases(in response: Data) -> [String: MotionCover]? {
        guard let fields = Protobuf.fields(of: Array(response)[...]) else { return nil }
        var covers: [String: MotionCover] = [:]
        for case (1, .bytes(let canvas)) in fields {
            guard let fields = Protobuf.fields(of: canvas) else { return nil }
            var video: URL?, uri: String?, type: UInt64 = 0
            for field in fields {
                switch field {
                case (2, .bytes(let bytes)): video = URL(string: String(decoding: bytes, as: UTF8.self))
                case (4, .varint(let value)): type = value
                case (5, .bytes(let bytes)): uri = String(decoding: bytes, as: UTF8.self)
                default: break
                }
            }
            // 1 to 3 are videos; 0 is a still image and 4 a GIF.
            guard let uri, covers[uri] == nil, (1...3).contains(type), let video, video.pathExtension == "mp4", HTTP.isAllowed(video)
            else { continue }
            covers[uri] = MotionCover(video: video, still: nil)
        }
        return covers
    }
}
