import Foundation
import Synchronization
import Testing
@testable import YTMCore

// MARK: - Networking & Settings

@Suite struct DiscordAllowlistAndSettingsTests {
    private func allowed(_ url: String) -> Bool {
        URL(string: url).map { HTTP.isAllowed($0) } ?? false
    }

    private func allowedSocket(_ url: String) -> Bool {
        URL(string: url).map { HTTP.isAllowedSocket($0) } ?? false
    }

    @Test func allowsOnlyDiscordHTTPSAndWSSHosts() {
        #expect(allowed("https://discord.com/api/v10/users/@me"))
        #expect(allowed("https://cdn.discordapp.com/avatars/123/abc.png?size=128"))
        #expect(!allowed("http://discord.com/api/v10/users/@me"), "plain HTTP")
        #expect(!allowed("https://evil.discord.com/api/v10/users/@me"), "exact host only")
        #expect(!allowed("https://discord.com.evil.com/api/v10/users/@me"))
        #expect(!allowed("https://discordapp.com/api/v10/users/@me"))

        #expect(allowedSocket("wss://gateway.discord.gg/?v=10&encoding=json"))
        #expect(allowedSocket("wss://gateway.discord.gg:443/?v=10&encoding=json"))
        #expect(allowedSocket("wss://gateway-us-east1-b.discord.gg/?v=10&encoding=json"))
        #expect(allowedSocket("wss://discord.gg/"))
        #expect(!allowedSocket("ws://gateway.discord.gg/?v=10&encoding=json"), "plain WS")
        #expect(!allowedSocket("https://gateway.discord.gg/"))
        #expect(!allowedSocket("wss://discord.gg.evil.com/"))
        #expect(!allowedSocket("wss://evildiscord.gg/"))
        #expect(!allowedSocket("wss://discord.com/"))
        #expect(!allowedSocket("wss://user:pass@gateway.discord.gg/"), "userinfo rejected")
        #expect(!allowedSocket("wss://user@gateway.discord.gg/"), "user rejected")
        #expect(!allowedSocket("wss://gateway.discord.gg:8443/"), "non-443 port rejected")
    }

    @Test func settingsDecodeMissingDiscordKeysAndBackupWithoutSecrets() throws {
        let legacy = try JSONDecoder().decode(Settings.self, from: Data(#"{"look":"dark"}"#.utf8))
        #expect(!legacy.discordEnabled)
        #expect(legacy.discordDisplay == .song)
        #expect(!legacy.discordShowWhenPaused)
        #expect(legacy.discordShowButton)
        #expect(!legacy.discordHideEpisodes)
        #expect(legacy.discordStatus == .online)
        #expect(legacy.discordAppName.isEmpty)

        var settings = Settings()
        settings.discordEnabled = true
        settings.discordDisplay = .artist
        settings.discordShowWhenPaused = true
        settings.discordShowButton = false
        settings.discordHideEpisodes = true
        settings.discordStatus = .dnd
        settings.discordAppName = "Lily Music"

        let data = try SettingsBackup.data(of: settings)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("token"))
        let restored = try SettingsBackup.settings(from: data, over: Settings())
        #expect(restored == settings)

        let badEnum = Data(#"{"app":"Lily","version":1,"settings":{"discordDisplay":"bogus","discordStatus":"invisible"}}"#.utf8)
        let kept = try SettingsBackup.settings(from: badEnum, over: settings)
        #expect(kept.discordDisplay == .artist)
        #expect(kept.discordStatus == .dnd)
    }
}

// MARK: - Models & Activity

@Suite struct DiscordModelsTests {
    private func sampleTrack(
        id: String = "dQw4w9WgXcQ",
        title: String = "Let It Happen",
        artists: String = "Tame Impala",
        album: String? = "Currents",
        thumbnail: String? = "https://lh3.googleusercontent.com/art=w60-h60-l90-rj",
        duration: Double = 200,
        position: Double = 50,
        speed: Double = 1.0,
        isPlaying: Bool = true,
        isEpisode: Bool = false,
        isUpload: Bool = false,
        isLocal: Bool = false
    ) -> DiscordTrack {
        DiscordTrack(
            id: id, title: title, artists: artists, album: album, thumbnail: thumbnail,
            duration: duration, position: position, speed: speed, isPlaying: isPlaying,
            isEpisode: isEpisode, isUpload: isUpload, isLocal: isLocal
        )
    }

    @Test func userDisplayNameAndAvatarURL() {
        let custom = DiscordUser(id: "175928847299117063", username: "tame", globalName: "Kevin", avatar: "a_123abc")
        #expect(custom.displayName == "Kevin")
        #expect(custom.avatarURL?.absoluteString == "https://cdn.discordapp.com/avatars/175928847299117063/a_123abc.webp?size=128")

        let fallback = DiscordUser(id: "175928847299117063", username: "tame", globalName: "", avatar: nil)
        #expect(fallback.displayName == "tame")
        let expectedIndex = (UInt64(175928847299117063) >> 22) % 6
        #expect(fallback.avatarURL?.absoluteString == "https://cdn.discordapp.com/embed/avatars/\(expectedIndex).png")

        let hostile = DiscordUser(id: "123", username: "tame", globalName: nil, avatar: "../evil")
        #expect(hostile.avatarURL?.absoluteString == "https://cdn.discordapp.com/embed/avatars/0.png")
    }

    @Test func clampsUTF16SafelyAcrossSurrogatePairs() {
        #expect(DiscordActivity.clampUTF16("   ").isEmpty)
        #expect(DiscordActivity.clampUTF16("A") == "A\u{3164}")
        #expect(DiscordActivity.clampUTF16("Hi") == "Hi")
        #expect(DiscordActivity.clampUTF16("🎵") == "🎵", "astral emoji is already 2 UTF-16 units")

        let exact = String(repeating: "a", count: 128)
        #expect(DiscordActivity.clampUTF16(exact) == exact)

        let over = String(repeating: "a", count: 129)
        let clampedASCII = DiscordActivity.clampUTF16(over)
        #expect(clampedASCII.utf16.count == 128)
        #expect(clampedASCII.hasSuffix("…"))

        let emojis = String(repeating: "🎵", count: 65)
        let clampedEmoji = DiscordActivity.clampUTF16(emojis)
        #expect(clampedEmoji.utf16.count == 127)
        #expect(clampedEmoji.hasSuffix("…"))
        #expect(clampedEmoji.unicodeScalars.count == 64)
    }

    @Test func validatesAndResizesArtworkURLs() {
        #expect(
            DiscordActivity.artworkURL(from: "https://lh3.googleusercontent.com/abc=w60-h60-l90-rj")
                == "https://lh3.googleusercontent.com/abc=w512-h512-l80-rj"
        )
        #expect(DiscordActivity.artworkURL(from: "https://i.ytimg.com/vi/abc/hqdefault.jpg") == "https://i.ytimg.com/vi/abc/hqdefault.jpg")
        #expect(DiscordActivity.artworkURL(from: "https://yt3.ggpht.com/abc=s88") == Thumbnail.resized("https://yt3.ggpht.com/abc=s88", edge: 512))
        #expect(DiscordActivity.artworkURL(from: "http://i.ytimg.com/vi/abc/hqdefault.jpg") == nil)
        #expect(DiscordActivity.artworkURL(from: "https://example.com/art.jpg") == nil)
        let tooLong = "https://i.ytimg.com/" + String(repeating: "a", count: 250)
        #expect(DiscordActivity.artworkURL(from: tooLong) == nil)
        #expect(
            DiscordActivity.artworkURL(
                from: "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg?sqp=-oaymwEcCOADEI4CSFXyq4qpAw4IARUAAIhCGAFwAcABBg==&rs=AOn4CLAbc"
            ) == "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"
        )
        #expect(
            DiscordActivity.artworkURL(from: "https://i.ytimg.com/vi/dQw4w9WgXcQ/sddefault.jpg?sqp=abc")
                == "https://i.ytimg.com/vi/dQw4w9WgXcQ/sddefault.jpg"
        )
        // Non-standard sizes and extra query parameters stay untouched so signed crops never 404
        let hq720 = "https://i.ytimg.com/vi/dQw4w9WgXcQ/hq720.jpg?sqp=abc&rs=def"
        #expect(DiscordActivity.artworkURL(from: hq720) == hq720)
        let extraParam = "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg?sqp=abc&custom=1"
        #expect(DiscordActivity.artworkURL(from: extraParam) == extraParam)
    }

    @Test func enforcesPrivacyRulesAndPausedState() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let prefs = DiscordPreferences(enabled: true, showWhenPaused: false, hideEpisodes: true)

        #expect(DiscordActivity.build(for: sampleTrack(isLocal: true), preferences: prefs, largeImage: nil, now: now) == nil)
        #expect(DiscordActivity.build(for: sampleTrack(isUpload: true), preferences: prefs, largeImage: nil, now: now) == nil)
        #expect(DiscordActivity.build(for: sampleTrack(isEpisode: true), preferences: prefs, largeImage: nil, now: now) == nil)
        #expect(DiscordActivity.build(for: sampleTrack(isPlaying: false), preferences: prefs, largeImage: nil, now: now) == nil)

        let allowBoth = DiscordPreferences(enabled: true, showWhenPaused: true, hideEpisodes: false)
        let pausedEpisode = DiscordActivity.build(for: sampleTrack(isPlaying: false, isEpisode: true), preferences: allowBoth, largeImage: nil, now: now)
        #expect(pausedEpisode != nil)
        #expect(pausedEpisode?.largeText == "Paused")
        #expect(pausedEpisode?.startTimestamp == nil && pausedEpisode?.endTimestamp == nil)
    }

    @Test func normalisesAppNameAcrossSurrogatesAndOversizedGraphemes() {
        #expect(DiscordActivity.normaliseAppName("   \n  ").isEmpty)
        #expect(DiscordActivity.normaliseAppName("  Lily Music  ") == "Lily Music")
        let exact = String(repeating: "a", count: 128)
        #expect(DiscordActivity.normaliseAppName(exact) == exact)
        let trailingSpaces = String(repeating: "a", count: 127) + "   " + "b"
        let normalised = DiscordActivity.normaliseAppName(trailingSpaces)
        #expect(normalised == String(repeating: "a", count: 127))
        #expect(normalised.utf16.count <= 128)

        let emojis = String(repeating: "🎵", count: 65)
        let clampedEmojis = DiscordActivity.normaliseAppName(emojis)
        #expect(clampedEmojis.utf16.count == 128)
        #expect(clampedEmojis.count == 64)

        // Single grapheme cluster exceeding 128 UTF-16 units falls back to unicode scalars without splitting surrogates
        let hugeCluster = "e" + String(repeating: "\u{0301}", count: 140)
        let fallback = DiscordActivity.normaliseAppName(hugeCluster)
        #expect(!fallback.isEmpty)
        #expect(fallback.utf16.count == 128)
    }

    @Test func bufferingKeepsEligibilityAndAlbumWhileOmittingTimestamps() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let prefs = DiscordPreferences(enabled: true, showWhenPaused: false)
        let bufferingTrack = DiscordTrack(
            id: "dQw4w9WgXcQ", title: "Let It Happen", artists: "Tame Impala", album: "Currents",
            thumbnail: nil, duration: 200, position: 50, speed: 1.0,
            isPlaying: true, isBuffering: true, isEpisode: false, isUpload: false, isLocal: false
        )
        #expect(DiscordActivity.isEligible(track: bufferingTrack, preferences: prefs))
        let activity = try #require(DiscordActivity.build(for: bufferingTrack, preferences: prefs, largeImage: nil, now: now))
        #expect(activity.largeText == "Currents")
        #expect(activity.startTimestamp == nil && activity.endTimestamp == nil)

        let preview = DiscordActivity.preview(for: bufferingTrack, preferences: prefs)
        #expect(preview.largeText == "Currents")
        #expect(!preview.showsTimestamps)
    }

    @Test func buildsSpeedAdjustedTimestampsButtonsAndPreviewParity() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let track = sampleTrack(duration: 200, position: 50, speed: 1.25)
        let prefs = DiscordPreferences(enabled: true, displayStyle: .song, showButton: true, appName: "  ")
        let activity = try #require(DiscordActivity.build(for: track, preferences: prefs, largeImage: "mp:external/abc", now: now))

        #expect(activity.applicationID == "1580443928241504298")
        #expect(activity.applicationID == DiscordPresenceService.applicationID)
        #expect(activity.name == "Lily")
        #expect(activity.type == 2)
        #expect(activity.statusDisplayType == 2)
        #expect(activity.details == "Let It Happen [1.25x]")
        #expect(activity.state == "Tame Impala")
        #expect(activity.largeImage == "mp:external/abc")
        #expect(activity.largeText == "Currents")
        #expect(activity.detailsURL == "https://music.youtube.com/watch?v=dQw4w9WgXcQ")
        #expect(activity.buttons == ["Listen on YouTube Music"])
        #expect(activity.buttonURLs == ["https://music.youtube.com/watch?v=dQw4w9WgXcQ"])
        // 50 / 1.25 = 40 s elapsed, 200 / 1.25 = 160 s total
        #expect(activity.startTimestamp == 960_000)
        #expect(activity.endTimestamp == 1_120_000)

        let preview = DiscordActivity.preview(for: track, preferences: prefs)
        #expect(preview.header == "Listening to Let It Happen [1.25x]")
        #expect(preview.details == activity.details)
        #expect(preview.state == activity.state)
        #expect(preview.largeText == activity.largeText)
        #expect(preview.buttonLabel == "Listen on YouTube Music")
        #expect(preview.showsTimestamps)

        let artistPrefs = DiscordPreferences(enabled: true, displayStyle: .artist, showButton: false, appName: "  ")
        let artistPreview = DiscordActivity.preview(for: track, preferences: artistPrefs)
        #expect(artistPreview.header == "Listening to Tame Impala")
        #expect(artistPreview.buttonLabel == nil)

        let appPrefs = DiscordPreferences(enabled: true, displayStyle: .app, showButton: true, appName: "Custom App")
        let appPreview = DiscordActivity.preview(for: track, preferences: appPrefs)
        #expect(appPreview.header == "Listening to Custom App")

        let ytmPrefs = DiscordPreferences(enabled: true, displayStyle: .youtubeMusic, showButton: true, appName: "Custom App")
        let ytmActivity = try #require(DiscordActivity.build(for: track, preferences: ytmPrefs, largeImage: nil, now: now))
        #expect(ytmActivity.name == "YouTube Music")
        #expect(ytmActivity.statusDisplayType == 0)
        let ytmPreview = DiscordActivity.preview(for: track, preferences: ytmPrefs)
        #expect(ytmPreview.header == "Listening to YouTube Music")

        let badID = DiscordActivity.build(for: sampleTrack(id: "bad/id?x=1"), preferences: prefs, largeImage: nil, now: now)
        #expect(badID?.detailsURL == nil)
        #expect(badID?.buttons.isEmpty == true)
    }

    @Test func validatesExternalAssetKeys() throws {
        #expect(DiscordActivity.assetKey(" external/ok123 ") == "mp:external/ok123")
        #expect(DiscordActivity.assetKey("mp:external/already") == nil, "only Discord's external/ paths become keys")
        #expect(DiscordActivity.assetKey("attachments/abc") == nil)
        #expect(DiscordActivity.assetKey("external/") == nil)
        #expect(DiscordActivity.assetKey("   ") == nil)
        #expect(DiscordActivity.assetKey("external/a\u{0}b") == nil)
        #expect(DiscordActivity.assetKey("external/" + String(repeating: "x", count: 320)) == nil)

        let activity = try #require(DiscordActivity.build(for: sampleTrack(), preferences: DiscordPreferences(enabled: true), largeImage: "mp:external/ok123", now: Date(timeIntervalSince1970: 1_000)))
        let wire = try JSON(data: try JSONEncoder().encode(activity.wirePayload))
        #expect(wire["assets", "large_image"].string == "mp:external/ok123")
    }

    @Test func handlesExtremeNumbersAndPreservesSpeedBadgeOnLongTitles() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let prefs = DiscordPreferences(enabled: true)

        // Tiny speed clamps rate to 0.25 without Int64 overflow and omits bogus [0x] badge
        let tinySpeed = try #require(DiscordActivity.build(for: sampleTrack(duration: 200, position: 50, speed: 1e-300), preferences: prefs, largeImage: nil, now: now))
        #expect(tinySpeed.details == "Let It Happen")
        #expect(tinySpeed.startTimestamp == 800_000)
        #expect(tinySpeed.endTimestamp == 1_600_000)

        // Huge duration and NaN never trap Int64 conversion
        let hugeDuration = try #require(DiscordActivity.build(for: sampleTrack(duration: .greatestFiniteMagnitude, position: 10, speed: 1.0), preferences: prefs, largeImage: nil, now: now))
        #expect(hugeDuration.startTimestamp == nil && hugeDuration.endTimestamp == nil)

        let nanValues = try #require(DiscordActivity.build(for: sampleTrack(duration: .nan, position: .nan, speed: .nan), preferences: prefs, largeImage: nil, now: now))
        #expect(nanValues.details == "Let It Happen")
        #expect(nanValues.startTimestamp == nil && nanValues.endTimestamp == nil)

        // Long titles truncate before appending speed badge so [1.25x] stays intact
        let longTitle = String(repeating: "a", count: 140)
        let badged = try #require(DiscordActivity.build(for: sampleTrack(title: longTitle, speed: 1.25), preferences: prefs, largeImage: nil, now: now))
        #expect(badged.details.utf16.count <= 128)
        #expect(badged.details.hasSuffix(" [1.25x]"))
    }

    @Test func equivalentAllowsTwoSecondTimestampDrift() throws {
        let prefs = DiscordPreferences(enabled: true)
        let a = try #require(DiscordActivity.build(for: sampleTrack(position: 20), preferences: prefs, largeImage: nil, now: Date(timeIntervalSince1970: 1_000)))
        let b = try #require(DiscordActivity.build(for: sampleTrack(position: 21.5), preferences: prefs, largeImage: nil, now: Date(timeIntervalSince1970: 1_000)))
        let c = try #require(DiscordActivity.build(for: sampleTrack(position: 23.0), preferences: prefs, largeImage: nil, now: Date(timeIntervalSince1970: 1_000)))
        #expect(DiscordActivity.equivalent(a, b))
        #expect(!DiscordActivity.equivalent(a, c))
        #expect(DiscordActivity.equivalent(nil, nil))
        #expect(!DiscordActivity.equivalent(a, nil))
    }
}

// MARK: - API

/// Intercepts test-only URLSession requests by path so parallel Discord API tests never collide
private final class FakeDiscordURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> (status: Int, headers: [String: String], body: Data)

    static let handlers = Mutex<[String: Handler]>([:])

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
              let handler = Self.handlers.withLock({ $0[url.path] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let reply = handler(request)
        guard let response = HTTPURLResponse(
            url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized) struct DiscordAPITests {
    private func stubSession() -> URLSession { ephemeralStubSession(for: FakeDiscordURLProtocol.self) }

    @Test func fetchesCurrentUserWithBearerHeaderOnly() async throws {
        let session = stubSession()
        let authHeader = Mutex<String?>(nil)
        let superPropsHeader = Mutex<String?>(nil)
        let userAgent = Mutex<String?>(nil)
        let path = "/api/v10/users/@me"
        FakeDiscordURLProtocol.handlers.withLock {
            $0[path] = { request in
                authHeader.withLock { $0 = request.value(forHTTPHeaderField: "Authorization") }
                superPropsHeader.withLock { $0 = request.value(forHTTPHeaderField: "X-Super-Properties") }
                userAgent.withLock { $0 = request.value(forHTTPHeaderField: "User-Agent") }
                return (200, [:], Data(#"{"id":"42","username":"lily","global_name":"Lily"}"#.utf8))
            }
        }
        defer { FakeDiscordURLProtocol.handlers.withLock { $0[path] = nil } }

        let user = try await DiscordAPI.fetchCurrentUser(accessToken: "oauth.access.1", session: session)
        #expect(user == DiscordUser(id: "42", username: "lily", globalName: "Lily", avatar: nil))
        #expect(authHeader.withLock { $0 } == "Bearer oauth.access.1")
        #expect(superPropsHeader.withLock { $0 } == nil)
        #expect(userAgent.withLock { $0 } == DiscordAPI.userAgent)

        FakeDiscordURLProtocol.handlers.withLock { $0[path] = { _ in (401, [:], Data(#"{}"#.utf8)) } }
        await #expect(throws: YTMError.self) {
            try await DiscordAPI.fetchCurrentUser(accessToken: "bad.tok", session: session)
        }
    }

    @Test func parsesAndClampsRetryAfter() throws {
        let url = try #require(URL(string: "https://discord.com/api/v10/users/@me"))
        let withHeader = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "12.5"]))
        #expect(DiscordAPI.parseRetryAfter(response: withHeader, body: Data()) == .milliseconds(12_500))

        let baseDate = try #require(try? Date("Wed, 21 Oct 2015 07:28:00 GMT", strategy: HTTP.date))
        let withDate = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "Wed, 21 Oct 2015 07:28:30 GMT"]))
        #expect(DiscordAPI.parseRetryAfter(response: withDate, body: Data(), now: baseDate) == .seconds(30))

        let withResetAfter = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["X-RateLimit-Reset-After": "9.5"]))
        #expect(DiscordAPI.parseRetryAfter(response: withResetAfter, body: Data()) == .milliseconds(9_500))

        let withBody = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: nil))
        #expect(DiscordAPI.parseRetryAfter(response: withBody, body: Data(#"{"retry_after":2}"#.utf8)) == .seconds(5))
        #expect(DiscordAPI.parseRetryAfter(response: withBody, body: Data(#"{"retry_after":9999}"#.utf8)) == .seconds(1800))
    }

    @Test func oauthRequestsIdentifyAsLilyWithoutClientFingerprint() async throws {
        let session = stubSession()
        let seen = Mutex<[(userAgent: String?, superProperties: String?)]>([])
        let paths = ["/api/v10/oauth2/token", "/api/v10/oauth2/token/revoke"]
        FakeDiscordURLProtocol.handlers.withLock { dict in
            for path in paths {
                dict[path] = { request in
                    seen.withLock {
                        $0.append((request.value(forHTTPHeaderField: "User-Agent"), request.value(forHTTPHeaderField: "X-Super-Properties")))
                    }
                    return (200, [:], Data(#"{"access_token":"a.1","refresh_token":"r.1","expires_in":604800}"#.utf8))
                }
            }
        }
        defer { FakeDiscordURLProtocol.handlers.withLock { dict in for path in paths { dict[path] = nil } } }

        _ = try await DiscordOAuth.exchange(code: "c.1", verifier: "v.1", redirectURI: "lily-auth://discord/callback", session: session)
        _ = try await DiscordOAuth.refresh(refreshToken: "r.0", session: session)
        await DiscordOAuth.revoke(token: "r.1", session: session)

        let requests = seen.withLock { $0 }
        #expect(requests.count == 3)
        for request in requests {
            #expect(request.userAgent == DiscordAPI.userAgent)
            #expect(request.superProperties == nil)
        }
        #expect(!DiscordAPI.userAgent.contains("Discord-iOS"))
    }

    @Test func assetCacheHonoursRetryAfterRemembersBadArtAndStopsAfterARefusal() {
        let start = ContinuousClock.now
        var cache = DiscordAssetCache()
        #expect(cache.cooldownEnd(at: start) == nil)
        cache.record(.rateLimited(.seconds(15)), for: "a", at: start)
        #expect(cache.cooldownEnd(at: start + .seconds(14)) == start + .seconds(15))
        #expect(cache.cooldownEnd(at: start + .seconds(15)) == nil)
        cache.record(.failed, for: "a", at: start)
        #expect(cache.cooldownEnd(at: start) == start + DiscordAssetCache.failureCooldown)

        // A transient failure leaves the art waiting, a definite bad answer means text alone for that URL only
        cache.record(.unusable, for: "bad", at: start)
        let afterFailure = [cache.artwork(for: "a"), cache.artwork(for: "bad"), cache.artwork(for: "other")]
        #expect(afterFailure == [.unknown, .textOnly, .unknown])

        cache.record(.resolved("mp:a"), for: "a", at: start)
        let resolved = cache.artwork(for: "a")
        #expect(resolved == .key("mp:a"))

        cache.record(.refused, for: "b", at: start)
        let afterRefusal = [cache.artwork(for: "c"), cache.artwork(for: "a")]
        #expect(afterRefusal == [.textOnly, .key("mp:a")], "one refusal means text alone for the session, keeping known keys")
        var declined = DiscordAssetCache()
        declined.record(.unauthorised, for: "a", at: start)
        #expect(declined.refused, "a 401 that survives the refresh declines the client too")
    }

    @Test func assetCachePersistsRoundTripWithTTLExpiryAndAccountIsolation() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let mono = ContinuousClock.now
        var cache = DiscordAssetCache()
        let recordedResolved = cache.record(.resolved("mp:external/ok1"), for: "u1", at: mono, wallNow: base)
        let recordedUnusable = cache.record(.unusable, for: "u2", at: mono, wallNow: base)
        let recordedFailed = cache.record(.failed, for: "u3", at: mono, wallNow: base)
        #expect(recordedResolved)
        #expect(recordedUnusable)
        #expect(!recordedFailed)

        let saved = cache.persisted(for: "acct-1", now: base.addingTimeInterval(60))
        let encoded = try JSONEncoder().encode(saved)
        let decoded = try JSONDecoder().decode(DiscordAssetCache.Persisted.self, from: encoded)

        var restored = DiscordAssetCache()
        restored.load(decoded, for: "acct-1", now: base.addingTimeInterval(3600))
        let restoredFirst = restored.artwork(for: "u1", now: base.addingTimeInterval(3600))
        let restoredSecond = restored.artwork(for: "u2", now: base.addingTimeInterval(3600))
        #expect(restoredFirst == .key("mp:external/ok1"))
        #expect(restoredSecond == .textOnly)

        // Different account ignores persisted entries
        var otherAccount = DiscordAssetCache()
        otherAccount.load(decoded, for: "acct-2", now: base.addingTimeInterval(60))
        let otherFirst = otherAccount.artwork(for: "u1", now: base.addingTimeInterval(60))
        #expect(otherFirst == .unknown)

        // Entries past the 7-day TTL expire on lookup and load
        let afterTTL = base.addingTimeInterval(DiscordAssetCache.entryTTL + 1)
        let expiredLookup = restored.artwork(for: "u1", now: afterTTL)
        #expect(expiredLookup == .unknown)
        var expiredLoad = DiscordAssetCache()
        expiredLoad.load(decoded, for: "acct-1", now: afterTTL)
        let expiredLoaded = expiredLoad.artwork(for: "u1", now: afterTTL)
        #expect(expiredLoaded == .unknown)
    }

    @Test func looksUpExternalAssetsWithHonestHeadersAndMapsStatuses() async throws {
        let session = stubSession()
        let path = "/api/v9/applications/\(DiscordPresenceService.applicationID)/external-assets"
        let reply = Mutex<(status: Int, headers: [String: String], body: String)>((200, [:], #"[{"external_asset_path":"external/ok123"}]"#))
        let seen = Mutex<URLRequest?>(nil)
        FakeDiscordURLProtocol.handlers.withLock {
            $0[path] = { request in
                seen.withLock { $0 = request }
                let answer = reply.withLock { $0 }
                return (answer.status, answer.headers, Data(answer.body.utf8))
            }
        }
        defer { FakeDiscordURLProtocol.handlers.withLock { $0[path] = nil } }
        let art = "https://i.ytimg.com/vi/abc/hqdefault.jpg"

        #expect(await DiscordAPI.lookUpExternalAsset(url: art, accessToken: "tok.1", session: session) == .resolved("mp:external/ok123"))
        let request = try #require(seen.withLock { $0 })
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer tok.1")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == DiscordAPI.userAgent)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "X-Super-Properties") == nil)

        let cases: [(Int, [String: String], String, DiscordAPI.AssetLookup)] = [
            (200, [:], #"[{"external_asset_path":"external/\#(String(repeating: "x", count: 320))"}]"#, .unusable),
            (200, [:], "[]", .unusable),
            (401, [:], "{}", .unauthorised),
            (403, [:], "{}", .refused),
            (400, [:], "{}", .unusable),
            (404, [:], "{}", .unusable),
            (408, [:], "{}", .failed),
            (409, [:], "{}", .failed),
            (425, [:], "{}", .failed),
            (413, [:], "{}", .unusable),
            (422, [:], "{}", .unusable),
            (429, ["Retry-After": "15"], "{}", .rateLimited(.seconds(15))),
            (500, [:], "{}", .failed),
        ]
        for (status, headers, body, expected) in cases {
            reply.withLock { $0 = (status, headers, body) }
            #expect(await DiscordAPI.lookUpExternalAsset(url: art, accessToken: "tok.1", session: session) == expected)
        }
    }
}

// MARK: - Gateway Protocol

@Suite struct DiscordGatewayTests {
    @Test func validatesResumeGatewayURLAndEncodesFrames() throws {
        #expect(
            DiscordGateway.gatewayURL(resumeURL: "wss://gateway-us-east1-b.discord.gg")?.absoluteString
                == "wss://gateway-us-east1-b.discord.gg/?v=10&encoding=json"
        )
        #expect(
            DiscordGateway.gatewayURL(resumeURL: "wss://gateway-us-east1-b.discord.gg?foo=bar&v=9")?.absoluteString
                == "wss://gateway-us-east1-b.discord.gg/?foo=bar&v=10&encoding=json"
        )
        #expect(
            DiscordGateway.gatewayURL(resumeURL: "wss://evil.example.com")?.absoluteString
                == DiscordGateway.defaultURL?.absoluteString
        )
        #expect(
            DiscordGateway.gatewayURL(resumeURL: "wss://user:pass@gateway.discord.gg")?.absoluteString
                == DiscordGateway.defaultURL?.absoluteString
        )

        let nullHeartbeat = DiscordGateway.heartbeat(seq: nil)
        #expect(nullHeartbeat.contains(#""d":null"#))
        let seqHeartbeat = DiscordGateway.heartbeat(seq: 7)
        let parsedHB = try JSON(data: Data(seqHeartbeat.utf8))
        #expect(parsedHB["op"].int == 1 && parsedHB["d"].int == 7)

        #expect(DiscordGateway.parse(.text(#"{"op":10,"d":{"heartbeat_interval":41250}}"#)) == .hello(intervalMs: 41250))
        #expect(DiscordGateway.parse(.text(#"{"op":11}"#)) == .heartbeatAck)
        #expect(DiscordGateway.parse(.text(#"{"t":null,"s":null,"op":11,"d":null}"#)) == .heartbeatAck)
        #expect(DiscordGateway.parse(.text(#"{"op":7}"#)) == .reconnect)
        #expect(DiscordGateway.parse(.text(#"{"op":9,"d":false}"#)) == .invalidSession(resumable: false))
        #expect(DiscordGateway.parse(.text(#"{"op":9,"d":true}"#)) == .invalidSession(resumable: true))
        #expect(
            DiscordGateway.parse(
                .text(#"{"op":0,"s":3,"t":"READY","d":{"v":10,"guilds":[{"id":"1"}],"session_id":"s1","resume_gateway_url":"wss://r.discord.gg"}}"#)
            ) == .ready(seq: 3, sessionID: "s1", resumeURL: "wss://r.discord.gg")
        )
        #expect(DiscordGateway.parse(.text(#"{"op":0,"s":4,"t":"SESSIONS_REPLACE","d":[{"status":"online"}]}"#)) == .dispatch(seq: 4))
        let identifyRaw = try #require(
            DiscordGateway.identify(accessToken: "oauth.tok")
        )
        let parsedIdentify = try JSON(data: Data(identifyRaw.utf8))
        #expect(parsedIdentify["d", "token"].string == "Bearer oauth.tok")
        #expect(parsedIdentify["d", "intents"].int == 0)
        #expect(parsedIdentify["d", "compress"].bool == false)
        #expect(parsedIdentify["d", "properties", "os"].string == "iOS")
        #expect(parsedIdentify["d", "properties", "browser"].string == "Lily")
        #expect(parsedIdentify["d", "properties", "device"].string == "Lily")
        #expect(!parsedIdentify["d", "properties", "client_uuid"].exists)
        #expect(!parsedIdentify["d", "properties", "device_vendor_id"].exists)
        #expect(!parsedIdentify["d", "presence"].exists)

        let resumeRaw = try #require(DiscordGateway.resume(accessToken: "oauth.tok", sessionID: "s1", seq: 7))
        let parsedResume = try JSON(data: Data(resumeRaw.utf8))
        #expect(parsedResume["d", "token"].string == "Bearer oauth.tok")
        #expect(parsedResume["d", "session_id"].string == "s1")
        #expect(parsedResume["d", "seq"].int == 7)

        #expect(DiscordGateway.closeAction(for: 4000) == .resumeImmediately)
        for code in [4001, 4002, 4003, 4005, 4006, 4007, 4009] {
            #expect(DiscordGateway.closeAction(for: code) == .freshIdentify)
        }
        #expect(DiscordGateway.closeAction(for: 4004) == .authenticationFailed)
        #expect(DiscordGateway.closeAction(for: 4008) == .rateLimited)
        #expect(DiscordGateway.backoff(attempt: 0) == .seconds(2))
        #expect(DiscordGateway.backoff(attempt: 1) == .seconds(4))
        #expect(DiscordGateway.backoff(attempt: 10) == .seconds(60))
    }
}
