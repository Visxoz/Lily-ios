import Foundation
import Synchronization

extension YTMusic {
    /// Pings the account's player response's stats URL with its cookie, so the play shows in its history and shapes
    /// its recommendations. Returns where the play's watch time goes, should YouTube say. A play the Premium path
    /// or an earlier cold report just resolved for this account reuses that answer's tracking rather than asking again.
    @concurrent
    public func reportPlay(videoId: String) async throws -> WatchTime? {
        // The stats ping only carries the cookie, so a brand channel's play would land in the login's own history.
        guard await auth.identity.page == nil else { return nil }
        return try await performPlayReport(
            videoId: videoId,
            sessionCookie: { await self.auth.sessionCookie },
            takeTracking: { id, login in
                PlayTrackings.shared.withLock { $0.take(videoId: id, login: login, at: .now) }
            },
            keepTracking: { player, id, login in
                PlayTrackings.shared.withLock { $0.keep(player, videoId: id, login: login, at: .now) }
            },
            fetchPlayer: { id, client in
                try await self.innerTube.post(
                    "player", body: PlayReport.body(videoId: id), client: client, fieldMask: PlayReport.fieldMask, locale: .english
                )
            },
            ping: PlayReport.ping
        )
    }

    func performPlayReport(
        videoId: String,
        sessionCookie: () async -> String?,
        takeTracking: (String, Int?) -> JSON?,
        keepTracking: (JSON, String, Int?) -> Void,
        fetchPlayer: (String, ClientProfile) async throws -> JSON,
        ping: (URL, String) async throws -> Void
    ) async throws -> WatchTime? {
        let client = ClientProfile.webRemix
        guard let cookie = await sessionCookie() else {
            throw YTMError(.notSignedIn, "Sign in to keep a YouTube history.")
        }
        let login = PlayReport.login(cookie)
        let kept = takeTracking(videoId, login)
        let player: JSON
        if let kept {
            player = kept
        } else {
            player = try await fetchPlayer(videoId, client)
            // Keep tracking only if the same account is still signed in after `/player` returns
            if let login, let current = await sessionCookie(), PlayReport.login(current) == login {
                keepTracking(player, videoId, login)
            }
        }
        // Both pings carry the same nonce, which ties the watch time to the play.
        let cpn = PlayReport.cpn()
        guard let url = PlayReport.statsURL(player["playbackTracking", "videostatsPlaybackUrl", "baseUrl"].string, client: client.name, cpn: cpn)
        else {
            throw YTMError(.parse, "YouTube didn't say where to report the play.")
        }
        try await ping(url, cookie)
        return WatchTime(player: player, client: client.name, cpn: cpn, login: login)
    }

    /// Tells YouTube what of the play was heard since the last ping, as the web player does.
    /// Refused once another account is signed in, as an old play's URL must not go with its cookie.
    @concurrent
    public func reportWatchTime(_ ping: WatchTime, _ watched: Watched) async throws {
        guard let cookie = await auth.sessionCookie else {
            throw YTMError(.notSignedIn, "Sign in to keep a YouTube history.")
        }
        guard PlayReport.login(cookie) == ping.login else {
            throw YTMError(.notSignedIn, "Another account is signed in.")
        }
        try await PlayReport.ping(ping.url(for: watched), cookie: cookie)
    }
}

/// Where a play's watch time goes, and when: the web player pings at the scheduled seconds, then at the interval.
public struct WatchTime: Sendable {
    let url: URL
    let scheduled: [Int]
    let every: Int
    /// Tells apart the account that reported the play, without keeping its cookie.
    let login: Int?

    /// Wider cadence when saving battery, in Low Data Mode, off screen, or playing a local download, so pings
    /// don't pin the cellular radio in high-power tail state.
    public static let coalescedInterval = 120

    /// When ping `n` is due, since the play started, with ping `n - 1` sent at `sent`.
    public func due(_ n: Int, sent: Duration, coalesced: Bool) -> Duration {
        if coalesced {
            return sent + .seconds(max(every, Self.coalescedInterval))
        }
        if n >= 0, n < scheduled.count,
           let next = scheduled[n...].first(where: { (n == 0 && $0 == 0 && sent == .zero) || .seconds($0) > sent }) {
            return .seconds(next)
        }
        return sent + .seconds(max(every, 1))
    }

    /// The ping reporting `watched`. Its numbers need no escaping.
    func url(for watched: Watched) -> URL {
        let seconds = { (value: Double) in String(format: "%.3f", value) }
        var items: [URLQueryItem] = []
        // The last ping may have nothing new to add.
        if !watched.stretches.isEmpty {
            items.append(URLQueryItem(name: "st", value: watched.stretches.map { seconds($0.lowerBound) }.joined(separator: ",")))
            items.append(URLQueryItem(name: "et", value: watched.stretches.map { seconds($0.upperBound) }.joined(separator: ",")))
        }
        items += [
            URLQueryItem(name: "cmt", value: seconds(watched.position)),
            URLQueryItem(name: "rt", value: seconds(watched.elapsed / .seconds(1))),
            URLQueryItem(name: "state", value: watched.paused ? "paused" : "playing"),
        ]
        if watched.last { items.append(URLQueryItem(name: "final", value: "1")) }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.percentEncodedQueryItems = (parts.percentEncodedQueryItems ?? []) + items
        return parts.url ?? url
    }
}

extension WatchTime {
    /// Nil when the player response has no watch-time URL, or one anywhere but youtube.com.
    init?(player: JSON, client: String, cpn: String, login: Int?) {
        let tracking = player["playbackTracking"]
        guard let url = PlayReport.statsURL(tracking["videostatsWatchtimeUrl", "baseUrl"].string, client: client, cpn: cpn) else { return nil }
        let scheduled = tracking["videostatsScheduledFlushWalltimeSeconds"].array.compactMap(\.int)
        self.init(
            url: url, scheduled: scheduled.isEmpty ? [10, 20, 30] : scheduled,
            every: tracking["videostatsDefaultFlushIntervalSeconds"].int ?? 40, login: login
        )
    }
}

/// What a watch-time ping reports.
public struct Watched: Sendable {
    /// Stretches heard since the last ping, in song seconds.
    public var stretches: [ClosedRange<Double>]
    /// Where the sound got to.
    public var position: Double
    /// Since the play started.
    public var elapsed: Duration
    public var paused: Bool
    /// The play has ended.
    public var last: Bool

    public init(stretches: [ClosedRange<Double>], position: Double, elapsed: Duration, paused: Bool, last: Bool) {
        self.stretches = stretches
        self.position = position
        self.elapsed = elapsed
        self.paused = paused
        self.last = last
    }
}

enum PlayReport {
    /// Only the tracking URLs, schedule and session flag, so a cold play report skips stream formats
    static let fieldMask = "playbackTracking(videostatsPlaybackUrl.baseUrl,videostatsWatchtimeUrl.baseUrl,videostatsScheduledFlushWalltimeSeconds,videostatsDefaultFlushIntervalSeconds),responseContext.serviceTrackingParams"

    /// A stats URL from the player response, for the play `cpn`. Nil without one, or when it is anywhere but
    /// youtube.com: it is sent the account's cookie.
    static func statsURL(_ base: String?, client: String, cpn: String) -> URL? {
        guard let base, var parts = URLComponents(string: base), HTTP.isYouTube(parts.host) else { return nil }
        parts.percentEncodedQueryItems = (parts.percentEncodedQueryItems ?? []) + [
            URLQueryItem(name: "ver", value: "2"),
            URLQueryItem(name: "c", value: client),
            URLQueryItem(name: "cpn", value: cpn),
        ]
        return parts.url.flatMap { HTTP.isAllowed($0) ? $0 : nil }
    }

    /// A GET as the web client, with the account's cookie. `HTTP` keeps the URL, which carries the session's
    /// tracking tokens, out of its errors.
    static func ping(_ url: URL, cookie: String) async throws {
        guard HTTP.isYouTube(url.host()) else { throw YTMError.blocked }
        var request = URLRequest(url: url)
        request.assumesHTTP3Capable = true
        request.allHTTPHeaderFields = ["User-Agent": ClientProfile.webRemix.userAgent, "Cookie": cookie]
        _ = try await HTTP.data(for: request)
    }

    static func login(_ cookie: String) -> Int? {
        GoogleAuth.login(cookie)?.hashValue
    }

    /// The login of the cookie stored now, if signed in.
    static func login(_ auth: GoogleAuth) async -> Int? {
        guard let cookie = await auth.sessionCookie else { return nil }
        return login(cookie)
    }

    private static let cpnAlphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

    /// YouTube refuses the web player's request without a timestamp, taking any from the last few weeks' players
    static func body(videoId: String) -> [String: Any] {
        let day = Int(Date.now.timeIntervalSince1970 / 86_400)
        return ["videoId": videoId, "playbackContext": ["contentPlaybackContext": ["signatureTimestamp": day - 14]]]
    }

    /// A client playback nonce, from the web player's alphabet.
    static func cpn() -> String {
        String(unsafeUninitializedCapacity: 16) { buf in
            for i in 0..<16 {
                buf[i] = cpnAlphabet[Int.random(in: 0..<cpnAlphabet.count)]
            }
            return 16
        }
    }
}

/// The `playbackTracking` of signed-in WEB_REMIX player answers the Premium path had, by video, so `reportPlay`
/// needn't ask again. Kept in memory for an hour so replays and reconnects reuse it without a cold `/player`.
struct PlayTrackings: Sendable {
    static let shared = Mutex(PlayTrackings())

    static let freshFor: Duration = .seconds(60 * 60)
    /// Downloads resolve many songs never played here.
    static let limit = 32

    private struct Kept: Sendable {
        let player: JSON
        let login: Int
        let at: ContinuousClock.Instant
    }

    private var kept: [String: Kept] = [:]

    /// `login` is the account the answer was asked as; nil keeps nothing. Nor does an answer YouTube gave signed
    /// out, as the Premium request doesn't watch for an ended session.
    mutating func keep(_ player: JSON, videoId: String, login: Int?, at now: ContinuousClock.Instant) {
        let tracking = player["playbackTracking"]
        guard let login, tracking["videostatsPlaybackUrl", "baseUrl"].string != nil, let raw = tracking.raw,
              !Renderers.answeredSignedOut(player) else { return }
        if kept[videoId] == nil, kept.count >= Self.limit {
            kept = kept.filter { now - $0.value.at < Self.freshFor }
            if kept.count >= Self.limit, let oldest = kept.min(by: { $0.value.at < $1.value.at }) {
                kept[oldest.key] = nil
            }
        }
        // Only the tracking, not the whole answer with its stream URLs.
        kept[videoId] = Kept(player: JSON(NSDictionary(object: raw, forKey: "playbackTracking" as NSString)), login: login, at: now)
    }

    /// A player answer holding only its tracking when fresh for `login`, kept until expiry so replays reuse it
    mutating func take(videoId: String, login: Int?, at now: ContinuousClock.Instant) -> JSON? {
        guard let entry = kept[videoId] else { return nil }
        guard now - entry.at < Self.freshFor else {
            kept.removeValue(forKey: videoId)
            return nil
        }
        guard entry.login == login else { return nil }
        return entry.player
    }

    mutating func clear() {
        kept.removeAll()
    }
}
