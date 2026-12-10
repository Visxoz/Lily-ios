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
        #expect(preview.name == activity.name)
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
        #expect(ytmPreview.name == "YouTube Music")

        let badID = DiscordActivity.build(for: sampleTrack(id: "bad/id?x=1"), preferences: prefs, largeImage: nil, now: now)
        #expect(badID?.detailsURL == nil)
        #expect(badID?.buttons.isEmpty == true)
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

// MARK: - API & Asset Cache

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

@Suite struct DiscordAPITests {
    private func stubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeDiscordURLProtocol.self]
        return URLSession(configuration: config)
    }

    @Test func fetchesCurrentUserWithBearerHeaderOnly() async throws {
        let session = stubSession()
        let authHeader = Mutex<String?>(nil)
        let superPropsHeader = Mutex<String?>(nil)
        let path = "/api/v10/users/@me"
        FakeDiscordURLProtocol.handlers.withLock {
            $0[path] = { request in
                authHeader.withLock { $0 = request.value(forHTTPHeaderField: "Authorization") }
                superPropsHeader.withLock { $0 = request.value(forHTTPHeaderField: "X-Super-Properties") }
                return (200, [:], Data(#"{"id":"42","username":"lily","global_name":"Lily"}"#.utf8))
            }
        }
        defer { FakeDiscordURLProtocol.handlers.withLock { $0[path] = nil } }

        let user = try await DiscordAPI.fetchCurrentUser(accessToken: "oauth.access.1", session: session)
        #expect(user == DiscordUser(id: "42", username: "lily", globalName: "Lily", avatar: nil))
        #expect(authHeader.withLock { $0 } == "Bearer oauth.access.1")
        #expect(superPropsHeader.withLock { $0 } == nil)

        FakeDiscordURLProtocol.handlers.withLock { $0[path] = { _ in (401, [:], Data(#"{}"#.utf8)) } }
        await #expect(throws: YTMError.self) {
            try await DiscordAPI.fetchCurrentUser(accessToken: "bad.tok", session: session)
        }
    }

    @Test func parsesAndClampsRetryAfter() throws {
        let url = try #require(URL(string: "https://discord.com/api/v9/applications/1/external-assets"))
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

    @Test func resolvesExternalAssetsAndHandlesStatusCodes() async {
        let session = stubSession()
        let capturedAuth = Mutex<String?>(nil)
        let capturedUA = Mutex<String?>(nil)
        let capturedSuperProps = Mutex<String?>(nil)
        func register(appID: String, status: Int, headers: [String: String] = [:], body: String) -> String {
            let path = "/api/v9/applications/\(appID)/external-assets"
            FakeDiscordURLProtocol.handlers.withLock {
                $0[path] = { request in
                    if appID == "9001" {
                        capturedAuth.withLock { $0 = request.value(forHTTPHeaderField: "Authorization") }
                        capturedUA.withLock { $0 = request.value(forHTTPHeaderField: "User-Agent") }
                        capturedSuperProps.withLock { $0 = request.value(forHTTPHeaderField: "X-Super-Properties") }
                    }
                    return (status, headers, Data(body.utf8))
                }
            }
            return path
        }
        let paths = [
            register(appID: "9001", status: 200, body: #"[{"external_asset_path":" external/ok123 "}]"#),
            register(appID: "9002", status: 200, body: #"[{"external_asset_path":"mp:external/already"}]"#),
            register(appID: "9003", status: 200, body: #"[{"external_asset_path":"\#(String(repeating: "x", count: 320))"}]"#),
            register(appID: "9004", status: 401, body: #"{}"#),
            register(appID: "9005", status: 403, body: #"{}"#),
            register(appID: "9006", status: 429, headers: ["Retry-After": "15"], body: #"{}"#),
            register(appID: "9007", status: 500, body: #"{}"#),
        ]
        defer {
            FakeDiscordURLProtocol.handlers.withLock { dict in
                for path in paths { dict[path] = nil }
            }
        }

        let normal = await DiscordAPI.resolveExternalAsset(url: "https://i.ytimg.com/a.jpg", accessToken: "tok.1", applicationID: "9001", session: session)
        #expect(normal == .resolved("mp:external/ok123"))
        #expect(capturedAuth.withLock { $0 } == "Bearer tok.1")
        #expect(capturedUA.withLock { $0 } == DiscordFingerprint.userAgent)
        #expect(capturedSuperProps.withLock { $0 }?.isEmpty == false)

        let prefixed = await DiscordAPI.resolveExternalAsset(url: "https://i.ytimg.com/b.jpg", accessToken: "tok.1", applicationID: "9002", session: session)
        #expect(prefixed == .resolved("mp:external/already"))

        let oversized = await DiscordAPI.resolveExternalAsset(url: "https://i.ytimg.com/c.jpg", accessToken: "tok.1", applicationID: "9003", session: session)
        #expect(oversized == .failed)

        let unauth = await DiscordAPI.resolveExternalAsset(url: "https://i.ytimg.com/d.jpg", accessToken: "tok.1", applicationID: "9004", session: session)
        #expect(unauth == .unauthorized)

        let forbidden = await DiscordAPI.resolveExternalAsset(url: "https://i.ytimg.com/e.jpg", accessToken: "tok.1", applicationID: "9005", session: session)
        #expect(forbidden == .failed, "403 on external-assets must not revoke the token")

        let limited = await DiscordAPI.resolveExternalAsset(url: "https://i.ytimg.com/f.jpg", accessToken: "tok.1", applicationID: "9006", session: session)
        #expect(limited == .rateLimited(retryAfter: .seconds(15)))

        let serverErr = await DiscordAPI.resolveExternalAsset(url: "https://i.ytimg.com/g.jpg", accessToken: "tok.1", applicationID: "9007", session: session)
        #expect(serverErr == .failed)
    }

    @Test func assetCacheBoundsDeduplicatesCoolsDownAndCancels() async {
        let clock = Mutex(ContinuousClock.now)
        let calls = Mutex(0)
        let cancelledFetch = Mutex(false)
        let cache = DiscordAssetCache(
            maxEntries: 2,
            initialCooldown: .seconds(30),
            maxCooldown: .seconds(120),
            now: { clock.withLock { $0 } },
            fetcher: { url, _ in
                let count = calls.withLock { count -> Int in
                    count += 1
                    return count
                }
                if url == "https://i.ytimg.com/dedupe.jpg" {
                    try? await Task.sleep(for: .milliseconds(30))
                    return .resolved("mp:dedupe-\(count)")
                }
                if url == "https://i.ytimg.com/slow-cancel.jpg" {
                    do {
                        try await Task.sleep(for: .seconds(5))
                    } catch {
                        cancelledFetch.withLock { $0 = true }
                        return .failed
                    }
                    return .resolved("mp:late")
                }
                if url.contains("fail") { return .failed }
                if url == "https://i.ytimg.com/limit.jpg" { return .rateLimited(retryAfter: .seconds(20)) }
                return .resolved("mp:\(url)")
            }
        )

        // Concurrent requests for one URL share one fetch
        async let first = cache.resolve(url: "https://i.ytimg.com/dedupe.jpg", accessToken: "tok")
        async let second = cache.resolve(url: "https://i.ytimg.com/dedupe.jpg", accessToken: "tok")
        let (r1, r2) = await (first, second)
        #expect(r1 == .resolved("mp:dedupe-1"))
        #expect(r2 == .resolved("mp:dedupe-1"))
        #expect(calls.withLock { $0 } == 1)

        // Cancelling the sole waiter cancels the in-flight fetch
        let slowTask = Task { await cache.resolve(url: "https://i.ytimg.com/slow-cancel.jpg", accessToken: "tok") }
        try? await Task.sleep(for: .milliseconds(25))
        slowTask.cancel()
        _ = await slowTask.value
        let cancelDeadline = ContinuousClock.now + .seconds(1)
        while !cancelledFetch.withLock({ $0 }), ContinuousClock.now < cancelDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(cancelledFetch.withLock { $0 })

        // LRU bounding to 2 entries
        _ = await cache.resolve(url: "https://i.ytimg.com/two.jpg", accessToken: "tok")
        _ = await cache.resolve(url: "https://i.ytimg.com/three.jpg", accessToken: "tok")
        #expect(await cache.count == 2)
        #expect(await cache.cached(for: "https://i.ytimg.com/dedupe.jpg") == nil)
        #expect(await cache.cached(for: "https://i.ytimg.com/three.jpg") == "mp:https://i.ytimg.com/three.jpg")

        // Per-URL failure cooldown and bounded failures dictionary
        let beforeFail = calls.withLock { $0 }
        #expect(await cache.resolve(url: "https://i.ytimg.com/fail1.jpg", accessToken: "tok") == .failed)
        #expect(await cache.resolve(url: "https://i.ytimg.com/fail1.jpg", accessToken: "tok") == .failed)
        #expect(calls.withLock { $0 } == beforeFail + 1, "second call during cooldown skips network")

        clock.withLock { $0 += .seconds(1) }
        _ = await cache.resolve(url: "https://i.ytimg.com/fail2.jpg", accessToken: "tok")
        clock.withLock { $0 += .seconds(1) }
        _ = await cache.resolve(url: "https://i.ytimg.com/fail3.jpg", accessToken: "tok")
        clock.withLock { $0 += .seconds(1) }
        _ = await cache.resolve(url: "https://i.ytimg.com/fail4.jpg", accessToken: "tok")
        #expect(await cache.failureCount <= 2, "failures dictionary never exceeds maxEntries")

        // Global 429 cooldown blocks other URLs too
        let beforeLimit = calls.withLock { $0 }
        let limited = await cache.resolve(url: "https://i.ytimg.com/limit.jpg", accessToken: "tok")
        guard case .rateLimited = limited else {
            Issue.record("Expected rateLimited")
            return
        }
        let blockedOther = await cache.resolve(url: "https://i.ytimg.com/fresh.jpg", accessToken: "tok")
        guard case .rateLimited = blockedOther else {
            Issue.record("Expected global rate limit")
            return
        }
        #expect(calls.withLock { $0 } == beforeLimit + 1)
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
            DiscordGateway.identify(accessToken: "oauth.tok", fingerprint: DiscordFingerprint.current)
        )
        let parsedIdentify = try JSON(data: Data(identifyRaw.utf8))
        #expect(parsedIdentify["d", "token"].string == "Bearer oauth.tok")
        #expect(parsedIdentify["d", "intents"].int == 0)
        #expect(parsedIdentify["d", "compress"].bool == false)
        #expect(parsedIdentify["d", "properties", "os"].string == "iOS")
        #expect(parsedIdentify["d", "properties", "browser"].string == "Discord iOS")
        #expect(parsedIdentify["d", "properties", "device"].string == "iPhone")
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
