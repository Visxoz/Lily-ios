import CryptoKit
import Foundation

enum LastFMAPI {
    typealias Params = [(name: String, value: String)]
    typealias Play = ScrobbleService.Play
    typealias Session = ScrobbleService.Session
    typealias Failure = ScrobbleService.Failure

    /// From the `LASTFM_API_KEY` and `LASTFM_API_SECRET` build settings.
    struct Keys: Sendable {
        var apiKey: String
        var apiSecret: String

        /// Nil in a build without them, whose settings expand to nothing.
        static let builtIn: Keys? = {
            func value(_ key: String) -> String? {
                (Bundle.main.object(forInfoDictionaryKey: key) as? String).flatMap { $0.isEmpty ? nil : $0 }
            }
            guard let apiKey = value("LastFMAPIKey"), let apiSecret = value("LastFMAPISecret") else { return nil }
            return Keys(apiKey: apiKey, apiSecret: apiSecret)
        }()
    }

    private static let endpoint = URL(string: "https://ws.audioscrobbler.com/2.0/")
    private static let authPage = "https://www.last.fm/api/auth/"

    /// Adds `api_sig`, the MD5 of every name and value in byte-wise name order, then the secret, as Last.fm requires
    static func sign(_ params: inout Params, secret: String) {
        params.sort { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
        var total = secret.utf8.count
        for (name, value) in params {
            total += name.utf8.count + value.utf8.count
        }
        // One contiguous buffer feeds MD5 in a single call instead of hashing 500+ small slices
        var bytes: [UInt8] = []
        bytes.reserveCapacity(total)
        for (name, value) in params {
            bytes.append(contentsOf: name.utf8)
            bytes.append(contentsOf: value.utf8)
        }
        bytes.append(contentsOf: secret.utf8)
        params.append(("api_sig", Insecure.MD5.hash(data: bytes).hex))
    }

    @concurrent
    static func call(_ method: String, _ params: Params = [], keys: Keys, allowsConstrained: Bool = true) async throws -> JSON {
        var params = params
        params.reserveCapacity(params.count + 4)
        params.append(("method", method))
        params.append(("api_key", keys.apiKey))
        sign(&params, secret: keys.apiSecret)
        // Unsigned, as Last.fm leaves it out of the signature.
        params.append(("format", "json"))

        guard let endpoint else { throw Failure.failed("Last.fm's address couldn't be read.") }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = HTTP.formEncoded(params)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let (data, status) = try await ScrobbleService.fetch(request, allowsConstrained: allowsConstrained)
        let json = try? JSON(data: data)
        if let json, let code = json["error"].int {
            throw failure(code: code, message: json["message"].string ?? "", method: method)
        }
        // Something other than Last.fm answering, as a gateway's error page, which would otherwise pass for a scrobble.
        guard (200..<300).contains(status) else { throw Failure.failed("Last.fm answered with an error.") }
        guard let json else { throw Failure.failed("Last.fm's answer couldn't be read.") }
        return json
    }

    static func failure(code: Int, message: String, method: String) -> Failure {
        let message = "Last.fm error \(code): \(message)"
        switch code {
        // An invalid or expired token, so connecting has to start again, or invalid parameters.
        case 4 where method.hasPrefix("auth."), 15 where method.hasPrefix("auth."), 6:
            return .rejected(message)
        case 9: return .signedOut
        case 14: return .notYetAllowed
        // An unknown or suspended API key, or a secret that doesn't match it.
        case 10, 13, 26: return .invalidKeys
        // Its rate limit, which doesn't say how long to wait.
        case 29: return .rateLimited(.seconds(30))
        // Anything else, 4 on a scrobble among them, is about the account or Last.fm rather than the play, so the
        // plays wait for later.
        default: return .failed(message)
        }
    }

    /// The page where the user allows access, and the token to ask for the session with once they have.
    static func authorise(keys: Keys) async throws -> (page: URL, token: String) {
        let reply = try await call("auth.getToken", keys: keys)
        guard let token = reply["token"].string, var page = URLComponents(string: authPage) else {
            throw Failure.failed("Last.fm's answer couldn't be read.")
        }
        page.queryItems = [URLQueryItem(name: "api_key", value: keys.apiKey), URLQueryItem(name: "token", value: token)]
        guard let url = page.url else { throw Failure.failed("Last.fm's answer couldn't be read.") }
        return (url, token)
    }

    static func session(token: String, keys: Keys) async throws -> Session {
        let reply = try await call("auth.getSession", [("token", token)], keys: keys)
        guard let name = reply["session", "name"].string, let key = reply["session", "key"].string else {
            throw Failure.failed("Last.fm's answer couldn't be read.")
        }
        return Session(name: name, key: key)
    }

    static func nowPlaying(_ play: Play, session: Session, keys: Keys) async throws {
        var params: Params = [("sk", session.key)]
        append(play, suffix: "", to: &params)
        // Ephemeral status pings stay off Low Data Mode links
        _ = try await call("track.updateNowPlaying", params, keys: keys, allowsConstrained: false)
    }

    static func scrobble(_ plays: [Play], session: Session, keys: Keys) async throws -> [String] {
        var params: Params = []
        params.reserveCapacity(1 + plays.count * 5 + 4)
        params.append(("sk", session.key))
        for (index, play) in plays.enumerated() {
            let suffix = "[\(index)]"
            append(play, suffix: suffix, to: &params)
            params.append(("timestamp" + suffix, String(play.timestamp)))
        }
        return ignored(try await call("track.scrobble", params, keys: keys))
    }

    static func love(_ play: Play, _ loved: Bool, session: Session, keys: Keys) async throws {
        let params: Params = [("sk", session.key), ("artist", play.artist), ("track", play.track)]
        _ = try await call(loved ? "track.love" : "track.unlove", params, keys: keys)
    }

    /// Each name followed by `suffix`, as `[0]` in a batch.
    private static func append(_ play: Play, suffix: String, to params: inout Params) {
        params.append(("artist" + suffix, play.artist))
        params.append(("track" + suffix, play.track))
        if let album = play.album { params.append(("album" + suffix, album)) }
        if let duration = play.duration { params.append(("duration" + suffix, String(duration))) }
    }

    /// One play comes back as an object and more as a list, with the codes as strings.
    static func ignored(_ reply: JSON) -> [String] {
        let plays = reply["scrobbles", "scrobble"]
        return (plays.isObject ? [plays] : plays.array).compactMap { play in
            let message = play["ignoredMessage"]
            guard let code = message["code"].int, code != 0 else { return nil }
            return "code \(code): \(message["#text"].string ?? "")"
        }
    }
}
