import Foundation
import Testing
@testable import YTMCore

@Suite struct AllowlistTests {
    private func allowed(_ url: String, allowing extra: String? = nil) -> Bool {
        URL(string: url).map { HTTP.isAllowed($0, allowing: extra) } ?? false
    }

    @Test func allowsYouTubeHostsOverHTTPS() {
        #expect(allowed("https://music.youtube.com/youtubei/v1/player"))
        #expect(allowed("https://www.youtube.com/s/player/abc/base.js"))
        #expect(allowed("https://rr3---sn-abc.googlevideo.com/videoplayback?x=1"))
        #expect(allowed("https://i.ytimg.com/vi/x/hqdefault.jpg"))
        #expect(allowed("https://lh3.googleusercontent.com/abc=w120-h120"))
        #expect(allowed("https://yt3.ggpht.com/abc=s88"))
        #expect(allowed("https://www.gstatic.com/youtube/media/ytm/images/pbg/liked-music-@576.png"))
        #expect(allowed("https://ws.audioscrobbler.com/2.0/"))
        #expect(allowed("https://www.last.fm/api/auth/?api_key=k&token=t"))
        #expect(allowed("https://api.listenbrainz.org/1/submit-listens"))
        #expect(allowed("https://music.apple.com/gb/new"))
        #expect(allowed("https://amp-api.music.apple.com/v1/catalog/gb/search"))
        #expect(allowed("https://mvod.itunes.apple.com/itunes-assets/a.m3u8"))
        #expect(allowed("https://is1-ssl.mzstatic.com/image/thumb/Video122/a.png/720x960bb.jpg"))
        #expect(allowed("https://lrc.red/s/USUG11904206.ttml"))
        #expect(allowed("https://lrclib.net/api/get?track_name=a"))
        #expect(allowed("https://krcs.kugou.com/download?id=1"))
        #expect(allowed("https://lyrics.api.dacubeking.com/v2/lyrics"))
        #expect(allowed("https://api.github.com/repos/Visxoz/Lily-ios/releases/latest"))
    }

    @Test func allowsOneMoreExactHostOnlyWhenNamed() {
        let host = "raw.githubusercontent.com"
        #expect(!allowed("https://raw.githubusercontent.com/a.csv"), "only the AI artists list's own fetch")
        #expect(allowed("https://raw.githubusercontent.com/a.csv", allowing: host))
        #expect(allowed("https://RAW.githubusercontent.com/a.csv", allowing: host))
        #expect(!allowed("http://raw.githubusercontent.com/a.csv", allowing: host), "plain HTTP")
        #expect(!allowed("https://x.raw.githubusercontent.com/", allowing: host))
        #expect(!allowed("https://raw.githubusercontent.com.evil.com/", allowing: host))
    }

    @Test func blocksEverythingElse() {
        #expect(!allowed("http://music.youtube.com/"), "plain HTTP")
        #expect(!allowed("https://youtube.com.evil.com/"))
        #expect(!allowed("https://evilyoutube.com/"))
        #expect(!allowed("https://example.com/image.jpg"))
        #expect(!allowed("https://accounts.google.com/"))
        #expect(!allowed("https://last.fm/"), "only Last.fm's own two hosts")
        #expect(!allowed("https://listenbrainz.org/"), "only ListenBrainz's API")
        #expect(!allowed("https://apple.com/"), "only Apple Music's own hosts")
        #expect(!allowed("https://mzstatic.com/"))
        #expect(!allowed("https://x.music.apple.com/"))
        #expect(!allowed("https://evil.lrc.red/"), "only the lyrics sites' own hosts")
        #expect(!allowed("https://mobilecdn.kugou.com/"))
        #expect(!allowed("https://api.dacubeking.com/"))
        #expect(!allowed("file:///etc/passwd"))
    }

    @Test func wordsFailuresWithoutURLs() {
        let error = YTMError(URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "https://a.googlevideo.com/x?sig=secret") as Any]))
        #expect(error.kind == .network)
        #expect(!error.message.contains("googlevideo"))
        #expect(YTMError(status: 403).status == 403)
        #expect(YTMError(status: 302).kind == .http)
    }

    @Test func aBodyIsReadOnlyUpToItsLimit() async throws {
        func body(_ count: Int, ends: Bool = true) async throws -> Data? {
            let (stream, continuation) = AsyncThrowingStream.makeStream(of: UInt8.self)
            for byte in 0..<count { continuation.yield(UInt8(byte)) }
            if ends { continuation.finish() }
            return try await HTTP.body(of: stream, limit: 4)
        }
        #expect(try await body(3) == Data([0, 1, 2]))
        #expect(try await body(4)?.count == 4, "exactly the limit")
        // Left open, so returning at all proves the read stopped
        #expect(try await body(5, ends: false) == nil)
        let (stalled, continuation) = AsyncThrowingStream.makeStream(of: UInt8.self)
        continuation.finish(throwing: URLError(.timedOut))
        await #expect(throws: YTMError.self) { try await HTTP.body(of: stalled, limit: 4) }
    }
}

@Suite struct ClientProfileTests {
    @Test func appClientsDescribeTheirDevice() {
        let context = ClientProfile.iOSProducer.context(hl: "en", visitorData: "V")
        #expect(context["clientName"] as? String == "IOS_PRODUCER")
        #expect(context["deviceModel"] as? String == "iPhone16,2")
        #expect(context["androidSdkVersion"] == nil)
        #expect(context["visitorData"] as? String == "V")
        #expect(context["userAgent"] as? String == ClientProfile.iOSProducer.userAgent)
        #expect(ClientProfile.androidMusic.context(hl: "en", visitorData: nil)["androidSdkVersion"] as? Int == 34)
        let web = ClientProfile.webRemix.context(hl: "en", visitorData: nil)
        #expect(web["deviceMake"] == nil && web["visitorData"] == nil)
        #expect(web["gl"] == nil, "no country named")
    }

    @Test func headersNameTheClient() {
        let headers = ClientProfile.webRemix.headers(visitorData: "V")
        #expect(headers["X-YouTube-Client-Name"] == "67")
        #expect(headers["Origin"] == "https://music.youtube.com")
        #expect(headers["Referer"] == "https://music.youtube.com/")
        #expect(headers["X-Goog-Visitor-Id"] == "V")
        let android = ClientProfile.androidMusic.headers(visitorData: nil)
        #expect(android["Origin"] == nil && android["X-Goog-Visitor-Id"] == nil)
        #expect(ClientProfile.visionOS.headers(visitorData: nil)["Origin"] == "https://music.youtube.com")
        #expect(ClientProfile.iOSProducer.headers(visitorData: nil)["Origin"] == "https://www.youtube.com")
    }

    @Test func buildsEndpointURLs() {
        let url = ClientProfile.webRemix.url("browse")
        #expect(url?.absoluteString == "https://music.youtube.com/youtubei/v1/browse?prettyPrint=false")
        #expect(ClientProfile.visionOS.url("player")?.absoluteString == "https://music.youtube.com/youtubei/v1/player?prettyPrint=false")
        #expect(ClientProfile.iOSProducer.url("player")?.absoluteString == "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")
        #expect(ClientProfile.plainStreamClients.map(\.name) == ["VISIONOS", "IOS_PRODUCER"])
    }

    @Test func asksInTheAppsLanguageOnlyWhenYouTubeKnowsIt() {
        #expect(InnerTube.youTubeLanguage("tr") == "tr")
        #expect(InnerTube.youTubeLanguage("zh-Hans") == "zh-Hans")
        #expect(InnerTube.youTubeLanguage("zh-Hant") == "zh-Hant")
        #expect(InnerTube.youTubeLanguage("es") == "es-419")
        #expect(InnerTube.youTubeLanguage("Base") == "en")
        #expect(InnerTube.youTubeLanguage(nil) == "en")
    }

    @Test func includesRegionInContextWhenProvided() {
        let withRegion = ClientProfile.webRemix.context(hl: "ja", gl: "JP", visitorData: nil)
        #expect(withRegion["hl"] as? String == "ja")
        #expect(withRegion["gl"] as? String == "JP")

        let withoutRegion = ClientProfile.webRemix.context(hl: "ja", gl: nil, visitorData: nil)
        #expect(withoutRegion["hl"] as? String == "ja")
        #expect(withoutRegion["gl"] == nil)
    }

    @Test func validatesLocaleCodesAndResolvesContentLocale() {
        #expect(YouTubeLocale.isValidLanguage("ja"))
        #expect(YouTubeLocale.isValidLanguage("zh-Hant"))
        #expect(!YouTubeLocale.isValidLanguage("AD"))
        #expect(!YouTubeLocale.isValidLanguage("xx"))
        #expect(!YouTubeLocale.isValidLanguage(""))

        #expect(YouTubeLocale.isValidRegion("JP"))
        #expect(YouTubeLocale.isValidRegion("US"))
        #expect(!YouTubeLocale.isValidRegion("AD"))
        #expect(!YouTubeLocale.isValidRegion("xx"))
        #expect(!YouTubeLocale.isValidRegion(""))

        let valid = ContentLocale(language: "ja", region: "JP")
        #expect(valid.hl == "ja" && valid.gl == "JP")

        let empty = ContentLocale(language: nil, region: nil)
        #expect(empty.hl == InnerTube.appLanguage && empty.gl == nil)

        let invalid = ContentLocale(language: "xx", region: "AD")
        #expect(invalid.hl == InnerTube.appLanguage && invalid.gl == nil)

        let store = FileStore(directory: .temporaryDirectory.appending(path: "ytm-locale-\(UUID().uuidString)"))
        let tube = InnerTube(auth: GoogleAuth(), store: store)
        let initial = tube.setLocale(ContentLocale(language: nil, region: nil))
        #expect(!initial.language && !initial.region)
        let sameEffective = tube.setLocale(ContentLocale(language: InnerTube.appLanguage, region: nil))
        #expect(!sameEffective.language && !sameEffective.region)
        let langChange = tube.setLocale(ContentLocale(language: InnerTube.appLanguage == "ja" ? "de" : "ja", region: nil))
        #expect(langChange.language && !langChange.region)
        let regionChange = tube.setLocale(ContentLocale(language: InnerTube.appLanguage == "ja" ? "de" : "ja", region: "JP"))
        #expect(!regionChange.language && regionChange.region)
        #expect(ContentLocale.english.hl == "en" && ContentLocale.english.gl == nil, "player and stats requests stay English")
    }
}

@Suite struct RefusalsTests {
    @Test func pausesOnlyAfterARunOfRefusals() {
        #expect(Refusals.pause(after: Refusals.run - 1) == nil, "stray ones only retry")
        #expect(Refusals.pause(after: Refusals.run) == .seconds(5))
        #expect(Refusals.pause(after: Refusals.run + 1) == .seconds(10))
        #expect(Refusals.pause(after: .max) == .seconds(40), "capped")
    }

    @Test func anAnswerEndsTheRun() async {
        let refusals = Refusals()
        for refused in Array(repeating: true, count: Refusals.run - 1) + [false] + Array(repeating: true, count: Refusals.run - 1) {
            refusals.answered(refused: refused)
        }
        #expect(await !refusals.waitForTurn())
    }

    @Test func aRunPausesAndAPauseIsOnlyExtended() async {
        // Shorter past the run, so a later refusal would cut the first pause short.
        let refusals = Refusals { $0 >= Refusals.run ? .milliseconds($0 == Refusals.run ? 300 : 1) : nil }
        for _ in 0...Refusals.run { refusals.answered(refused: true) }
        let clock = ContinuousClock()
        let started = clock.now
        #expect(await refusals.waitForTurn())
        #expect(clock.now - started > .milliseconds(200))
    }
}

@Suite struct VisitorDataTests {
    private actor Issuer {
        private(set) var fetches = 0
        func issue() -> String {
            fetches += 1
            return "v\(fetches)"
        }
    }

    @Test func keepsAFreshIDOnlyOnceItWorks() async throws {
        let issuer = Issuer()
        let store = FileStore(directory: .temporaryDirectory.appending(path: "ytm-visitor-\(UUID().uuidString)"))
        let visitor = VisitorData(store: store) { await issuer.issue() }
        #expect(try await visitor.value() == "v1")
        #expect(try await visitor.candidate(replacing: "v1") == "v2")
        #expect(try await visitor.value() == "v1", "a candidate that failed too isn't kept")
        await visitor.adopt("v2", replacing: "v1")
        #expect(try await visitor.value() == "v2")
        #expect(try await visitor.candidate(replacing: "v1") == "v2", "another caller replaced it already")
        await visitor.adopt("v3", replacing: "v1")
        #expect(try await visitor.value() == "v2", "a late adoption changes nothing")
        #expect(await issuer.fetches == 2)
    }

    @Test func forgettingFetchesANewIDAndDropsAnAdoptionStartedBefore() async throws {
        let issuer = Issuer()
        let store = FileStore(directory: .temporaryDirectory.appending(path: "ytm-visitor-\(UUID().uuidString)"))
        let visitor = VisitorData(store: store) { await issuer.issue() }
        #expect(try await visitor.value() == "v1")
        let candidate = try await visitor.candidate(replacing: "v1")
        await visitor.forget()
        await visitor.adopt(candidate, replacing: "v1")
        #expect(try await visitor.value() == "v3", "neither the forgotten ID nor its candidate is sent")
        #expect(store.load(Saved.self, from: .visitor)?.value == "v3")
    }

    @Test func ignoresASavedIDThatIsNoHeader() async throws {
        let issuer = Issuer()
        let store = FileStore(directory: .temporaryDirectory.appending(path: "ytm-visitor-\(UUID().uuidString)"))
        store.save(Saved(value: "a\r\nb", fetched: .now), to: .visitor)
        let visitor = VisitorData(store: store) { await issuer.issue() }
        #expect(try await visitor.value() == "v1")
    }

    /// VisitorData's saved file, in the same shape.
    private struct Saved: Codable, Sendable {
        let value: String
        let fetched: Date
    }

    @Test(.timeLimit(.minutes(1))) func sendsADayOldIDWhileANewOneIsFetched() async throws {
        let issuer = Issuer()
        let store = FileStore(directory: .temporaryDirectory.appending(path: "ytm-visitor-\(UUID().uuidString)"))
        store.save(Saved(value: "old", fetched: .now.addingTimeInterval(-2 * 86_400)), to: .visitor)
        let visitor = VisitorData(store: store) { await issuer.issue() }
        var value = try await visitor.value()
        #expect(value == "old", "no request waits on the refresh")
        while value == "old" {
            await Task.yield()
            value = try await visitor.value()
        }
        #expect(value == "v1")
        #expect(await issuer.fetches == 1)
    }
}

@Suite struct AppReleaseTests {
    @Test func offersOnlyANewerRelease() {
        #expect(AppRelease.isNewer("v1.0.10", than: "1.0.9"))
        #expect(!AppRelease.isNewer("v1.0.4", than: "1.0.4"))
        #expect(!AppRelease.isNewer("v1.0.3", than: "1.0.4"))
        #expect(AppRelease.isNewer("1.1", than: "1.0.4"))
    }
}
