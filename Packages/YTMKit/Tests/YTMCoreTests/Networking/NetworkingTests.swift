import Foundation
import os
import Synchronization
import Testing
import zlib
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
        #expect(allowed("https://music.163.com/api/song/lyric?id=1"))
        #expect(allowed("https://lyrics.api.dacubeking.com/v2/lyrics"))
        #expect(allowed("https://api.github.com/repos/Visxoz/Lily-ios/releases/latest"))
    }

    @Test func allowsOneMoreExactHostOnlyWhenNamed() {
        let host = "raw.githubusercontent.com"
        #expect(!allowed("https://raw.githubusercontent.com/a.csv"), "only the AI artists list's own fetch")
        #expect(allowed("https://raw.githubusercontent.com/a.csv", allowing: host))
        #expect(allowed("https://RAW.githubusercontent.com/a.csv", allowing: host))
        #expect(allowed("https://raw.githubusercontent.com/a.csv", allowing: "RAW.GITHUBUSERCONTENT.COM"))
        #expect(!allowed("http://raw.githubusercontent.com/a.csv", allowing: host), "plain HTTP")
        #expect(!allowed("https://x.raw.githubusercontent.com/", allowing: host))
        #expect(!allowed("https://raw.githubusercontent.com.evil.com/", allowing: host))
    }

    @Test func blocksEverythingElse() {
        #expect(!allowed("http://music.youtube.com/"), "plain HTTP")
        #expect(!allowed("https://person@music.youtube.com/"))
        #expect(!allowed("https://music.youtube.com:444/"))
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

    @Test func redirectsKeepCredentialsAndBodiesAtTheirOriginAndRespectNetworkPreferences() throws {
        let host = try #require(URL(string: "https://music.youtube.com/browse"))
        let other = try #require(URL(string: "https://lh3.googleusercontent.com/cover"))
        let target = URLRequest(url: other)
        var original = URLRequest(url: host)
        original.allowsExpensiveNetworkAccess = false
        original.allowsConstrainedNetworkAccess = false
        original.allowsCellularAccess = false
        let redirected = try #require(HTTP.allowedRedirect(target, from: original))
        #expect(!redirected.allowsExpensiveNetworkAccess && !redirected.allowsConstrainedNetworkAccess && !redirected.allowsCellularAccess)
        for name in ["Cookie", "Authorization", "x-tidal-token", "X-Goog-Visitor-Id"] {
            var signed = original
            signed.setValue("private", forHTTPHeaderField: name)
            #expect(HTTP.allowedRedirect(target, from: signed) == nil)
            #expect(HTTP.allowedRedirect(signed, from: target) == nil)
            #expect(HTTP.allowedRedirect(signed, from: original)?.url == host)
        }
        original.httpMethod = "POST"
        original.httpBody = Data("private".utf8)
        #expect(HTTP.allowedRedirect(target, from: original) == nil)
        #expect(HTTP.allowedRedirect(target, from: nil) == nil)

        // Extra allowlisted host permits redirects on that host alone
        let ghFrom = URLRequest(url: try #require(URL(string: "https://raw.githubusercontent.com/a/b/main/1.txt")))
        let ghTo = URLRequest(url: try #require(URL(string: "https://raw.githubusercontent.com/a/b/main/2.txt")))
        #expect(HTTP.allowedRedirect(ghTo, from: ghFrom) == nil)
        #expect(HTTP.allowedRedirect(ghTo, from: ghFrom, allowing: HTTP.githubFiles)?.url == ghTo.url)

        // A script's fetch stays on its host even as an anonymous read
        let anonymous = URLRequest(url: host)
        #expect(HTTP.allowedRedirect(target, from: anonymous) != nil)
        #expect(HTTP.allowedRedirect(target, from: anonymous, sameHost: true) == nil)
        #expect(HTTP.allowedRedirect(anonymous, from: anonymous, sameHost: true)?.url == host)
    }

    @Test func streamsComeOnlyFromGooglesVideoHosts() throws {
        func stream(_ url: String) throws -> Bool { HTTP.isStream(try #require(URL(string: url))) }
        #expect(try stream("https://rr1---sn-aa1.googlevideo.com/videoplayback?id=1"))
        #expect(try !stream("https://lh3.googleusercontent.com/videoplayback"), "allowed, but no stream host")
        #expect(try !stream("http://rr1.googlevideo.com/videoplayback"))
        #expect(try !stream("https://googlevideo.com.evil.example/videoplayback"))
    }

    @Test func wordsFailuresWithoutURLs() {
        let error = YTMError(URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "https://a.googlevideo.com/x?sig=secret") as Any]))
        #expect(error.kind == .network)
        #expect(!error.message.contains("googlevideo"))
        #expect(YTMError(status: 403).status == 403)
        #expect(YTMError(status: 302).kind == .http)

        // Constrained or expensive policy refusals must not masquerade as definite offline errors
        let offline = YTMError(URLError(.notConnectedToInternet))
        #expect(offline.definiteOffline && !offline.constrained)
        let constrained = YTMError(URLError(
            .notConnectedToInternet,
            userInfo: [NSURLErrorNetworkUnavailableReasonKey: URLError.NetworkUnavailableReason.constrained.rawValue]
        ))
        #expect(constrained.constrained && !constrained.definiteOffline)
        let expensive = YTMError(URLError(
            .notConnectedToInternet,
            userInfo: [NSURLErrorNetworkUnavailableReasonKey: URLError.NetworkUnavailableReason.expensive.rawValue]
        ))
        #expect(expensive.constrained && !expensive.definiteOffline)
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
        #expect(ClientProfile.plainStreamClients.map(\.name) == ["VISIONOS", "VISIONOS 0.1", "IOS_PRODUCER"])
        #expect(ClientProfile.olderVisionOS.context(hl: "en", visitorData: nil)["clientName"] as? String == "VISIONOS", "YouTube's own name for it")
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
        let tube = InnerTube(auth: GoogleAuth(persists: false), store: store)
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

    /// Two days old, or saved while the clock was a week ahead
    @Test(.timeLimit(.minutes(1)), arguments: [-2.0, 7.0])
    func sendsAStaleIDWhileANewOneIsFetched(savedDaysFromNow days: Double) async throws {
        let issuer = Issuer()
        let store = FileStore(directory: .temporaryDirectory.appending(path: "ytm-visitor-\(UUID().uuidString)"))
        store.save(Saved(value: "old", fetched: .now.addingTimeInterval(days * 86_400)), to: .visitor)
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

private func gunzip(_ data: Data) -> Data? {
    guard !data.isEmpty else { return nil }
    var stream = z_stream()
    let started = inflateInit2_(
        &stream,
        MAX_WBITS + 16,
        ZLIB_VERSION,
        Int32(MemoryLayout<z_stream>.size)
    )
    guard started == Z_OK else { return nil }
    defer { _ = inflateEnd(&stream) }

    var output = Data()
    var chunk = [UInt8](repeating: 0, count: 4_096)
    let status: Int32 = data.withUnsafeBytes { input in
        guard let inBase = input.baseAddress?.assumingMemoryBound(to: Bytef.self) else { return Z_DATA_ERROR }
        stream.next_in = UnsafeMutablePointer(mutating: inBase)
        stream.avail_in = uInt(data.count)
        while true {
            let step: Int32 = chunk.withUnsafeMutableBufferPointer { buffer in
                guard let outBase = buffer.baseAddress else { return Z_BUF_ERROR }
                stream.next_out = outBase
                stream.avail_out = uInt(buffer.count)
                return inflate(&stream, Z_NO_FLUSH)
            }
            let produced = chunk.count - Int(stream.avail_out)
            if produced > 0 { output.append(chunk, count: produced) }
            if step == Z_STREAM_END { return step }
            guard step == Z_OK else { return step }
        }
    }
    return status == Z_STREAM_END ? output : nil
}

@Suite(.serialized) struct ConditionalHTTPAndReleaseTests: StubbedSuite {
    static let stub = StubLog()
    private let session = StubServer<ConditionalHTTPAndReleaseTests>.session

    @Test func conditionalDataHandles200And304WithAndWithoutLimit() async throws {
        let url = try #require(URL(string: "https://api.github.com/repos/Visxoz/Lily-ios/releases/latest"))
        Self.stub.reset([
            .init(status: 200, headers: ["ETag": "\"tag-1\""], body: Data("hello".utf8)),
            .init(status: 304, headers: ["ETag": "\"tag-1\""], body: Data()),
            .init(status: 304, headers: ["ETag": "\"tag-1\""], body: Data()),
            .init(status: 200, headers: [:], body: Data("12345".utf8)),
        ])

        let modified = try await HTTP.conditionalData(for: URLRequest(url: url), etag: nil, session: session)
        guard case .modified(let body, let response) = modified else {
            Issue.record("expected modified response")
            return
        }
        #expect(body == Data("hello".utf8))
        #expect(response.value(forHTTPHeaderField: "ETag") == "\"tag-1\"")

        let notModified = try await HTTP.conditionalData(for: URLRequest(url: url), etag: "\"tag-1\"", session: session)
        guard case .notModified(let r304) = notModified else {
            Issue.record("expected 304 response")
            return
        }
        #expect(r304.statusCode == 304)

        let limited304 = try await HTTP.conditionalData(for: URLRequest(url: url), etag: "\"tag-1\"", session: session, limit: 16)
        guard case .notModified = limited304 else {
            Issue.record("expected 304 on limited stream")
            return
        }

        await #expect(throws: YTMError(status: 413)) {
            _ = try await HTTP.conditionalData(for: URLRequest(url: url), etag: nil, session: session, limit: 4)
        }

        let blocked = try #require(URL(string: "https://example.com/file"))
        await #expect(throws: YTMError.blocked) {
            _ = try await HTTP.conditionalData(for: URLRequest(url: blocked), etag: nil, session: session)
        }

        let seen = Self.stub.seenRequests.withLock(\.self)
        try #require(seen.count == 4)
        #expect(seen[0].value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(seen[1].value(forHTTPHeaderField: "If-None-Match") == "\"tag-1\"")
        #expect(seen[2].value(forHTTPHeaderField: "If-None-Match") == "\"tag-1\"")
    }

    @Test func etagStorePersistsAndValidatesExtendedAttributes() throws {
        let file = URL.temporaryDirectory.appending(path: "ytm-etag-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(ETagStore.load(for: file) == nil)
        ETagStore.save("\"abc\"", for: file)
        #expect(ETagStore.load(for: file) == "\"abc\"")

        // Rejects empty strings and ASCII control bytes while allowing HTAB
        #expect(!ETagStore.isValid(""))
        #expect(ETagStore.isValid("W/\"a\tb\""))
        for bad in ["bad\r\nheader", "bad\0nul", "bad\u{07}bel", "bad\u{1F}us", "bad\u{7F}del"] {
            #expect(!ETagStore.isValid(bad))
        }
        ETagStore.save("bad\r\nheader", for: file)
        #expect(ETagStore.load(for: file) == nil, "invalid header clears stored ETag")

        // Oversized ETags clear any stale xattr instead of leaving the old one behind
        ETagStore.save("\"kept\"", for: file)
        #expect(ETagStore.load(for: file) == "\"kept\"")
        ETagStore.save(String(repeating: "a", count: ETagStore.maxLength + 1), for: file)
        #expect(ETagStore.load(for: file) == nil, "oversized ETag removes existing xattr")
    }

    @Test func appReleaseCachesFor24HoursAndRevalidatesWith304() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-release-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = dir.appending(path: "app-release.json", directoryHint: .notDirectory)
        let start = Date(timeIntervalSince1970: 1_750_000_000)

        // Corrupt cache is ignored and refetched cleanly
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: cache)

        Self.stub.reset([
            .init(status: 200, headers: ["ETag": "\"rel-1\""], body: Data(#"{"tag_name":"v1.2.0"}"#.utf8)),
            .init(status: 304, headers: ["ETag": "\"rel-1\""], body: Data()),
        ])

        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: start))
        // Within 24 hours, zero network calls
        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: start.addingTimeInterval(3_600)))
        #expect(await !AppRelease.hasUpdate(current: "1.2.0", cacheFile: cache, session: session, now: start.addingTimeInterval(3_600)))
        #expect(Self.stub.seenRequests.withLock(\.self).count == 1)

        // Past 24 hours, sends If-None-Match and refreshes timestamp on 304
        let nextDay = start.addingTimeInterval(25 * 3_600)
        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: nextDay))
        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: nextDay.addingTimeInterval(600)))

        let seen = Self.stub.seenRequests.withLock(\.self)
        try #require(seen.count == 2)
        #expect(!seen[0].allowsConstrainedNetworkAccess)
        #expect(seen[0].assumesHTTP3Capable)
        #expect(seen[1].value(forHTTPHeaderField: "If-None-Match") == "\"rel-1\"")
        #expect(!seen[1].allowsConstrainedNetworkAccess)
        #expect(seen[1].assumesHTTP3Capable)

        // An invalid ETag on 304 preserves the cached ETag rather than replacing it
        Self.stub.reset([
            .init(status: 304, headers: ["ETag": ""], body: Data()),
            .init(status: 304, headers: ["ETag": "\"rel-2\""], body: Data()),
        ])
        let dayThree = nextDay.addingTimeInterval(25 * 3_600)
        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: dayThree))
        let afterInvalid = try JSONDecoder().decode(AppRelease.CachedCheck.self, from: Data(contentsOf: cache))
        #expect(afterInvalid.etag == "\"rel-1\"", "empty ETag on 304 keeps previous valid ETag")

        let dayFour = dayThree.addingTimeInterval(25 * 3_600)
        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: dayFour))
        let afterValid = try JSONDecoder().decode(AppRelease.CachedCheck.self, from: Data(contentsOf: cache))
        #expect(afterValid.etag == "\"rel-2\"", "valid updated ETag on 304 replaces previous ETag")
    }

    @Test func appReleaseKeepsNotesThrough304AndRefetchesAPreNotesCache() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-release-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = dir.appending(path: "app-release.json", directoryHint: .notDirectory)
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Written before notes were kept, so the ETag mustn't be sent
        try JSONEncoder().encode(AppRelease.CachedCheck(etag: "\"old\"", checkedAt: start, latestTag: "v1.2.0")).write(to: cache)

        Self.stub.reset([
            .init(status: 200, headers: ["ETag": "\"rel-1\""], body: Data(###"{"tag_name":"v1.2.0","body":"## Changelog\n\n- Fixed."}"###.utf8)),
            .init(status: 304, headers: ["ETag": "\"rel-1\""], body: Data()),
        ])
        let nextDay = start.addingTimeInterval(25 * 3_600)
        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: nextDay))
        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: nextDay.addingTimeInterval(25 * 3_600)))

        let seen = Self.stub.seenRequests.withLock(\.self)
        try #require(seen.count == 2)
        #expect(seen[0].value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(seen[1].value(forHTTPHeaderField: "If-None-Match") == "\"rel-1\"")
        let notes = AppRelease.notes(cacheFile: cache)
        #expect(notes?.version == "1.2.0")
        #expect(notes?.text == "## Changelog\n\n- Fixed.")
    }

    @Test func conditionalFilePreservesETagOnInvalidOrUnchanged304AndUpdatesWhenValid() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-condfile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "list.txt", directoryHint: .notDirectory)
        let url = try #require(URL(string: "https://raw.githubusercontent.com/org/repo/main/file.txt"))
        let log = Logger(subsystem: "Lily", category: "Tests")
        let unread = YTMError(.parse, "unread")

        Self.stub.reset([
            .init(status: 200, headers: ["ETag": "\"v1\""], body: Data("ok".utf8)),
            .init(status: 304, headers: ["ETag": ""], body: Data()),
            .init(status: 304, headers: ["ETag": "bad\u{07}etag"], body: Data()),
            .init(status: 304, headers: ["ETag": "\"v1\""], body: Data()),
            .init(status: 304, headers: ["ETag": "\"v2\""], body: Data()),
        ])

        let first = try await HTTP.conditionalFile(
            at: file, from: url, existing: nil, session: session,
            allowing: HTTP.githubFiles, limit: 128, log: log, unread: unread
        ) { String(decoding: $0, as: UTF8.self) }
        #expect(first == "ok" && ETagStore.load(for: file) == "\"v1\"")

        for expected in ["\"v1\"", "\"v1\"", "\"v1\"", "\"v2\""] {
            let value = try await HTTP.conditionalFile(
                at: file, from: url, existing: first, session: session,
                allowing: HTTP.githubFiles, limit: 128, log: log, unread: unread
            ) { String(decoding: $0, as: UTF8.self) }
            #expect(value == "ok")
            #expect(ETagStore.load(for: file) == expected)
        }
    }

    @Test func httpBodyRespectsSessionAllowingAndLimit() async throws {
        let url = try #require(URL(string: "https://raw.githubusercontent.com/org/repo/main/eq.txt"))
        Self.stub.reset([
            .init(status: 200, headers: [:], body: Data("abcd".utf8)),
            .init(status: 200, headers: [:], body: Data("abcde".utf8)),
        ])
        let within = try await HTTP.body(of: URLRequest(url: url), session: session, allowing: HTTP.githubFiles, limit: 4)
        #expect(within == Data("abcd".utf8))
        let over = try await HTTP.body(of: URLRequest(url: url), session: session, allowing: HTTP.githubFiles, limit: 4)
        #expect(over == nil)
    }

    @Test func unredirectedEnforcesAllowlistLimitAndPreservesStatusBodies() async throws {
        let discord = try #require(URL(string: "https://discord.com/api/v10/oauth2/token"))
        Self.stub.reset([
            .init(status: 429, headers: ["Retry-After": "5"], body: Data(#"{"retry_after":5}"#.utf8)),
            .init(status: 200, headers: [:], body: Data("12345".utf8)),
        ])
        let (body, response) = try await HTTP.unredirected(URLRequest(url: discord), session: session, limit: 128)
        #expect(response.statusCode == 429)
        #expect(body == Data(#"{"retry_after":5}"#.utf8))

        await #expect(throws: URLError.self) {
            _ = try await HTTP.unredirected(URLRequest(url: discord), session: session, limit: 4)
        }
        let blocked = try #require(URL(string: "https://example.com/token"))
        await #expect(throws: YTMError.blocked) {
            _ = try await HTTP.unredirected(URLRequest(url: blocked), session: session)
        }
    }

    @Test func boundedDownloadEnforcesAllowlistLimitAndStatus() async throws {
        let url = try #require(URL(string: "https://canvaz.scdn.co/clip.mp4"))
        Self.stub.reset([
            .init(status: 200, headers: ["Content-Length": "4"], body: Data("clip".utf8)),
            .init(status: 200, headers: ["Content-Length": "10"], body: Data("0123456789".utf8)),
            .init(status: 429, headers: ["Retry-After": "60"], body: Data("busy".utf8)),
            .init(status: 429, headers: ["Content-Length": "32"], body: Data(repeating: UInt8(ascii: "x"), count: 32)),
        ])
        let seenStatuses = Mutex<[Int]>([])
        let file = try await HTTP.download(URLRequest(url: url), session: session, limit: 4) { http in
            seenStatuses.withLock { $0.append(http.statusCode) }
        }
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try Data(contentsOf: file) == Data("clip".utf8))

        await #expect(throws: YTMError(status: 413)) {
            _ = try await HTTP.download(URLRequest(url: url), session: session, limit: 4) { http in
                seenStatuses.withLock { $0.append(http.statusCode) }
            }
        }
        await #expect(throws: YTMError(status: 429)) {
            _ = try await HTTP.download(URLRequest(url: url), session: session, limit: 128) { http in
                seenStatuses.withLock { $0.append(http.statusCode) }
            }
        }
        // Oversized non-2xx error body reports its HTTP status rather than 413
        await #expect(throws: YTMError(status: 429)) {
            _ = try await HTTP.download(URLRequest(url: url), session: session, limit: 4) { http in
                seenStatuses.withLock { $0.append(http.statusCode) }
            }
        }
        let reported = seenStatuses.withLock(\.self)
        #expect(reported.contains(200) && reported.contains(429))

        let blocked = try #require(URL(string: "https://example.com/clip.mp4"))
        await #expect(throws: YTMError.blocked) {
            _ = try await HTTP.download(URLRequest(url: blocked), session: session) { _ in }
        }
    }

    @Test func innerTubePostTakesCookiesIndependentlyOfWatchesSession() async throws {
        let auth = GoogleAuth(persists: false)
        let cookie = try #require(HTTPCookie(properties: [
            .name: "SAPISID", .value: "abc", .domain: ".youtube.com", .path: "/",
        ]))
        try await auth.signIn(cookies: [cookie])
        let dir = URL.temporaryDirectory.appending(path: "ytm-cookies-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileStore(directory: dir)
        let tube = InnerTube(auth: auth, store: store, session: session)

        // watchesSession: false with default takesCookies: true rotates Set-Cookie without firing signInLost
        let signedOutPayload = Data(#"{"responseContext":{"serviceTrackingParams":[{"params":[{"key":"logged_in","value":"0"}]}]}}"#.utf8)
        Self.stub.reset([
            .init(status: 200, headers: ["Set-Cookie": "SIDCC=rot1; Domain=.youtube.com; Path=/"], body: signedOutPayload),
            .init(status: 200, headers: ["Set-Cookie": "SIDCC=rot2; Domain=.youtube.com; Path=/"], body: Data("{}".utf8)),
        ])
        _ = try await tube.post("account/account_menu", watchesSession: false)
        #expect(await auth.sessionCookie == "SAPISID=abc; SIDCC=rot1")

        // takesCookies: false ignores Set-Cookie rotation
        _ = try await tube.post("account/account_menu", watchesSession: false, takesCookies: false)
        #expect(await auth.sessionCookie == "SAPISID=abc; SIDCC=rot1")
        await auth.signOut()
    }
}

// Unchecked Sendable, only moved across threads under ChunkStub.pendingError's Mutex
private struct HeldChunkError: @unchecked Sendable {
    let stub: ChunkStub
    let error: URLError
}

private final class ChunkStub: URLProtocol {
    enum Mode: Sendable {
        case chunks(status: Int, headers: [String: String], parts: [Data], errorAfter: URLError? = nil)
        case holdAfterFirst(Data)
        case failImmediately(URLError)
    }

    static let modes = Mutex<[Mode]>([])
    static let stopped = Mutex(0)
    static let held = Mutex(0)
    static let pendingError = Mutex<HeldChunkError?>(nil)

    static func reset(_ modes: [Mode]) {
        self.modes.withLock { $0 = modes }
        stopped.withLock { $0 = 0 }
        held.withLock { $0 = 0 }
        pendingError.withLock { $0 = nil }
    }

    static func triggerError() {
        let held = pendingError.withLock { current -> HeldChunkError? in
            let copy = current
            current = nil
            return copy
        }
        if let held {
            held.stub.client?.urlProtocol(held.stub, didFailWithError: held.error)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func stopLoading() {
        Self.stopped.withLock { $0 += 1 }
    }

    override func startLoading() {
        let mode = Self.modes.withLock { $0.isEmpty ? Mode.chunks(status: 500, headers: [:], parts: []) : $0.removeFirst() }
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        switch mode {
        case .failImmediately(let error):
            client?.urlProtocol(self, didFailWithError: error)
        case .holdAfterFirst(let first):
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/octet-stream"]) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: first)
            Self.held.withLock { $0 += 1 }
        case .chunks(let status, let headers, let parts, let errorAfter):
            var allHeaders = headers
            if allHeaders["Content-Type"] == nil { allHeaders["Content-Type"] = "application/octet-stream" }
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: allHeaders) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for part in parts {
                client?.urlProtocol(self, didLoad: part)
            }
            if let errorAfter {
                Self.pendingError.withLock { $0 = HeldChunkError(stub: self, error: errorAfter) }
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct HTTPChunkStreamTests {
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChunkStub.self]
        return URLSession(configuration: config)
    }()

    @Test func streamsChunksValidatesStatusAndCancelsOnEarlyStop() async throws {
        let url = try #require(URL(string: "https://lyrics.api.dacubeking.com/v2/lyrics"))
        ChunkStub.reset([
            .chunks(status: 200, headers: [:], parts: [Data("first-".utf8), Data("second".utf8)]),
            .chunks(status: 429, headers: ["Retry-After": "60"], parts: []),
            .failImmediately(URLError(.timedOut)),
            .chunks(status: 200, headers: [:], parts: [Data("partial".utf8)], errorAfter: URLError(.networkConnectionLost)),
            .holdAfterFirst(Data("hello".utf8)),
        ])

        var parts: [Data] = []
        for try await chunk in try await HTTP.chunks(for: URLRequest(url: url), session: session) {
            parts.append(chunk)
        }
        #expect(!parts.isEmpty && parts.reduce(Data(), +) == Data("first-second".utf8))

        let seenStatus = Mutex(0)
        await #expect(throws: YTMError(status: 429)) {
            _ = try await HTTP.chunks(for: URLRequest(url: url), session: session) { response in
                seenStatus.withLock { $0 = response.statusCode }
            }
        }
        #expect(seenStatus.withLock(\.self) == 429)

        await #expect(throws: YTMError.self) {
            _ = try await HTTP.chunks(for: URLRequest(url: url), session: session)
        }

        let midStream = try await HTTP.chunks(for: URLRequest(url: url), session: session)
        var gotPartial = Data()
        await #expect(throws: YTMError.self) {
            for try await chunk in midStream {
                gotPartial += chunk
                ChunkStub.triggerError()
            }
        }
        #expect(gotPartial == Data("partial".utf8))

        // Breaking out of the stream early cancels the underlying URLSessionDataTask
        let beforeStops = ChunkStub.stopped.withLock(\.self)
        do {
            let stream = try await HTTP.chunks(for: URLRequest(url: url), session: session)
            for try await chunk in stream {
                #expect(chunk == Data("hello".utf8))
                break
            }
        }
        for _ in 0..<250 {
            if ChunkStub.stopped.withLock(\.self) > beforeStops { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(ChunkStub.stopped.withLock(\.self) > beforeStops)

        let blocked = try #require(URL(string: "https://example.com/stream"))
        await #expect(throws: YTMError.blocked) {
            _ = try await HTTP.chunks(for: URLRequest(url: blocked), session: session)
        }

        let githubFile = try #require(URL(string: "https://raw.githubusercontent.com/org/repo/main/a.txt"))
        await #expect(throws: YTMError.blocked) {
            _ = try await HTTP.chunks(for: URLRequest(url: githubFile), session: session)
        }
    }

    @Test func aFastProducerCannotBufferPastTheMetadataLimit() async throws {
        let request = URLRequest(url: try #require(URL(string: "https://music.youtube.com/")))
        ChunkStub.reset([
            .chunks(status: 200, headers: [:], parts: [Data("ab".utf8), Data("cdefgh".utf8)]),
            .chunks(status: 200, headers: [:], parts: [Data("abcd".utf8)]),
        ])
        let stream = try await HTTP.chunks(for: request, session: session, limit: 4)
        var prefix = Data()
        await #expect(throws: YTMError(status: 413)) {
            for try await chunk in stream { prefix.append(chunk) }
        }
        #expect(prefix == Data("abcd".utf8))
        var exact = Data()
        for try await chunk in try await HTTP.chunks(for: request, session: session, limit: 4) {
            exact.append(chunk)
        }
        #expect(exact == prefix)
    }

    @Test func aSecondResponseCannotRenewTheByteLimit() async throws {
        let request = URLRequest(url: try #require(URL(string: "https://music.youtube.com/")))
        ChunkStub.reset([
            .chunks(status: 200, headers: [:], parts: [Data(count: 3)]),
            .chunks(status: 200, headers: [:], parts: [Data(count: 3)]),
        ])
        let first = Mutex<URLSessionDataTask?>(nil)
        let session = session
        // URLProtocol can merge the headers, so send the second set straight to the task's delegate.
        func sendSecondResponse(policy: HTTP.BodyPolicy) async throws {
            _ = try await HTTP.boundedData(
                for: request, session: session, limit: 4, policy: policy,
                configure: { task in first.withLock { $0 = task as? URLSessionDataTask } }
            ) { response in
                guard let task = first.withLock({ $0.take() }), let delegate = task.delegate as? any URLSessionDataDelegate else { return }
                delegate.urlSession?(session, dataTask: task, didReceive: response) { disposition in
                    #expect(disposition == .cancel)
                }
            }
        }
        await #expect(throws: YTMError.unreadable) { try await sendSecondResponse(policy: .success) }
        await #expect(throws: URLError(.badServerResponse)) { try await sendSecondResponse(policy: .unredirected) }
    }

    @Test func boundedReadsStopAtOverflowWithoutWaitingForTheServerToFinish() async throws {
        let url = try #require(URL(string: "https://music.youtube.com/bounded"))
        let request = URLRequest(url: url)
        ChunkStub.reset([
            .chunks(status: 200, headers: [:], parts: [Data([0, 1, 2])]),
            .holdAfterFirst(Data(count: 5)),
            .failImmediately(URLError(.timedOut)),
            .chunks(status: 200, headers: [:], parts: [Data(count: 3), Data(count: 2)]),
        ])
        #expect(try await HTTP.body(of: request, session: session, limit: 4) == Data([0, 1, 2]))
        #expect(try await HTTP.body(of: request, session: session, limit: 4) == nil)
        await #expect(throws: YTMError.self) { try await HTTP.body(of: request, session: session, limit: 4) }
        let configured = Mutex(false)
        await #expect(throws: YTMError(status: 413)) {
            try await HTTP.conditionalData(for: request, etag: nil, session: session, limit: 4) { task in
                configured.withLock { $0 = task.state == .suspended }
            }
        }
        let wasConfigured = configured.withLock { $0 }
        #expect(wasConfigured)
    }

    @Test func apiReadsLimitDecodedBytesAndStillReportTheHeaders() async throws {
        let request = URLRequest(url: try #require(URL(string: "https://music.youtube.com/browse")))
        ChunkStub.reset([
            .chunks(status: 200, headers: ["Content-Length": "10"], parts: []),
            .chunks(status: 200, headers: [:], parts: [Data(count: 3), Data(count: 2)]),
            .chunks(status: 403, headers: [:], parts: [Data(count: (64 << 10) + 1)]),
            .chunks(status: 200, headers: [:], parts: [Data([1, 2]), Data([3, 4])]),
        ])
        let statuses = Mutex<[Int]>([])
        let answer: @Sendable (HTTPURLResponse) -> Void = { http in statuses.withLock { $0.append(http.statusCode) } }
        for _ in 0..<2 {
            await #expect(throws: YTMError(status: 413)) {
                try await HTTP.data(for: request, session: session, retries: 1, limit: 4, answered: answer)
            }
        }
        // Too large to check for a permission error, don't risk repeating it
        await #expect(throws: YTMError(status: 403)) {
            try await HTTP.data(for: request, session: session, retries: 1, retryDelay: { _ in .zero }, answered: answer)
        }
        let exact = try await HTTP.data(for: request, session: session, limit: 4, answered: answer)
        #expect(exact.0 == Data([1, 2, 3, 4]))
        #expect(statuses.withLock(\.self) == [200, 200, 403, 200])
    }

    @Test func apiReadsRetryTimeoutsAndIgnoreServerErrorBodies() async throws {
        let request = URLRequest(url: try #require(URL(string: "https://music.youtube.com/browse")))
        ChunkStub.reset([
            .failImmediately(URLError(.timedOut)),
            .chunks(status: 503, headers: ["Content-Length": "1024"], parts: [Data(count: 100)]),
            .chunks(status: 200, headers: [:], parts: [Data([42])]),
        ])
        var answers: [Int] = []
        let result = try await HTTP.data(
            for: request, session: session, retries: 2, limit: 1, retryDelay: { _ in .zero },
            answered: { answers.append($0.statusCode) }
        )
        #expect(result.0 == Data([42]) && answers == [503, 200])
    }

    @Test func boundedBodyEnforcesExactLimitContentLengthAndCancellation() async throws {
        let url = try #require(URL(string: "https://music.youtube.com/bounded"))
        ChunkStub.reset([
            .chunks(status: 200, headers: ["Content-Length": "5"], parts: [Data("123".utf8), Data("45".utf8)]),
            .chunks(status: 200, headers: [:], parts: [Data("123".utf8), Data("456".utf8)]),
            .chunks(status: 200, headers: ["Content-Length": "10"], parts: [Data("0123456789".utf8)]),
            .holdAfterFirst(Data("part".utf8)),
        ])
        let exact = try await HTTP.body(of: URLRequest(url: url), session: session, limit: 5)
        #expect(exact == Data("12345".utf8), "exact limit succeeds")
        let chunkOverflow = try await HTTP.body(of: URLRequest(url: url), session: session, limit: 5)
        #expect(chunkOverflow == nil, "chunked overflow past limit returns nil")
        let headerOverflow = try await HTTP.body(of: URLRequest(url: url), session: session, limit: 5)
        #expect(headerOverflow == nil, "oversized Content-Length aborts early")

        let beforeHeld = ChunkStub.held.withLock(\.self)
        let task = Task { try await HTTP.body(of: URLRequest(url: url), session: session, limit: 100) }
        // Cancel only once the first chunk is in flight rather than racing a fixed sleep
        for _ in 0..<250 {
            if ChunkStub.held.withLock(\.self) > beforeHeld { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test func hostAllowlistHandlesCaseLeadingDotsEmptyAndNonASCII() {
        let cases: [(host: String, domain: String, expected: Bool)] = [
            ("music.youtube.com", "YOUTUBE.COM", true),
            ("YOUTUBE.COM", "youtube.com", true),
            ("evilyoutube.com", "youtube.com", false),
            (".youtube.com", "youtube.com", false),
            ("..youtube.com", "youtube.com", false),
            (".café.com", "café.com", false),
            ("", "youtube.com", false),
            ("youtube.com", "", false),
            ("café.youtube.com", "youtube.com", true),
            ("CAFÉ.YOUTUBE.COM", "youtube.com", true),
            ("youtube.com", "café.com", false),
        ]
        for entry in cases {
            #expect(HostAllowlist.isHost(entry.host, within: entry.domain) == entry.expected, "\(entry.host) in \(entry.domain)")
        }
    }
}

@Suite struct WireOptimisationTests {
    @Test func innerTubeGzipRoundTripsAndRespectsThreshold() throws {
        let small = Data(repeating: UInt8(ascii: "a"), count: InnerTube.gzipMinimumBytes - 1)
        let smallEncoded = InnerTube.encodedBody(small)
        #expect(smallEncoded.contentEncoding == nil)
        #expect(smallEncoded.data == small)

        let payload = Data(String(repeating: #"{"context":{"client":"WEB_REMIX"},"browseId":"FEmusic_home"}"#, count: 20).utf8)
        #expect(payload.count >= InnerTube.gzipMinimumBytes)
        let encoded = InnerTube.encodedBody(payload)
        #expect(encoded.contentEncoding == "gzip")
        #expect(encoded.data.count + InnerTube.gzipOverheadBytes < payload.count)
        #expect(Array(encoded.data.prefix(3)) == [0x1f, 0x8b, 0x08], "RFC 1952 gzip header")
        #expect(gunzip(encoded.data) == payload)
        #expect(InnerTube.gzip(Data()) == nil)

        // High-entropy data that cannot beat header overhead is sent uncompressed
        var state: UInt64 = 0x1234_5678_9abc_def0
        let randomBytes = Data((0..<InnerTube.gzipMinimumBytes).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: state >> 56)
        })
        let incompressible = InnerTube.encodedBody(randomBytes)
        #expect(incompressible.contentEncoding == nil)
        #expect(incompressible.data == randomBytes)
    }

    @Test func visitorRequestIsMaskedAndUsesHTTP3() throws {
        let request = try VisitorData.visitorRequest()
        #expect(request.value(forHTTPHeaderField: "X-Goog-FieldMask") == "responseContext.visitorData")
        #expect(request.assumesHTTP3Capable)
    }

    @Test func preconnectAndArtworkCacheRespectWireBudgets() throws {
        #expect(YTMusic.artworkHosts(signedIn: false) == ["yt3.googleusercontent.com", "lh3.googleusercontent.com", "i.ytimg.com"])
        #expect(YTMusic.artworkHosts(signedIn: true) == ["yt3.googleusercontent.com", "lh3.googleusercontent.com"])
        let url = try #require(URL(string: "https://lh3.googleusercontent.com/generate_204"))
        let request = YTMusic.preconnectRequest(url)
        #expect(request.httpMethod == "GET")
        #expect(!request.allowsConstrainedNetworkAccess && !request.allowsExpensiveNetworkAccess)
        #expect(request.timeoutInterval <= 3)
        #expect(request.assumesHTTP3Capable)
        #expect(HTTP.artworkCache.diskCapacity == 128 << 20)
    }

    @Test func accountMenuSessionCheckReadsSignedInState() throws {
        let signedIn = try JSON(data: Data(#"""
            {"actions":[{"openPopupAction":{"popup":{"multiPageMenuRenderer":{"header":
              {"activeAccountHeaderRenderer":{"accountName":{"runs":[{"text":"Alex"}]}}}}}}}]}
            """#.utf8))
        #expect(Account.isSignedIn(menu: signedIn))

        let signedOutFlag = try JSON(data: Data(#"""
            {"responseContext":{"serviceTrackingParams":[{"params":[{"key":"logged_in","value":"0"}]}]},
             "actions":[{"openPopupAction":{"popup":{"multiPageMenuRenderer":{"header":
              {"activeAccountHeaderRenderer":{"accountName":{"runs":[{"text":"Alex"}]}}}}}}}]}
            """#.utf8))
        #expect(!Account.isSignedIn(menu: signedOutFlag))
        #expect(!Account.isSignedIn(menu: try JSON(data: Data(#"{"actions":[]}"#.utf8))))
    }

    @Test func playTrackingsReusesWithinHourWithoutSingleUseEviction() throws {
        #expect(PlayTrackings.freshFor == .seconds(60 * 60))
        var kept = PlayTrackings()
        let now = ContinuousClock.now
        let player = try JSON(data: Data(#"{"streamingData":{},"playbackTracking":{"videostatsPlaybackUrl":{"baseUrl":"https://s.youtube.com/api/stats/playback?ns=yt"}}}"#.utf8))
        kept.keep(player, videoId: "v1", login: 42, at: now)

        let first = kept.take(videoId: "v1", login: 42, at: now + .seconds(5))
        let replay = kept.take(videoId: "v1", login: 42, at: now + .seconds(30 * 60))
        #expect(first?["playbackTracking", "videostatsPlaybackUrl", "baseUrl"].string == "https://s.youtube.com/api/stats/playback?ns=yt")
        #expect(replay?["playbackTracking", "videostatsPlaybackUrl", "baseUrl"].string == "https://s.youtube.com/api/stats/playback?ns=yt")
        #expect(kept.take(videoId: "v1", login: 99, at: now + .seconds(30 * 60)) == nil, "wrong login refused")
        #expect(kept.take(videoId: "v1", login: 42, at: now + PlayTrackings.freshFor) == nil, "expired at 60 minutes")
    }
}

@Suite struct AppReleaseTests {
    @Test func offersOnlyANewerRelease() {
        #expect(AppRelease.isNewer("v1.0.10", than: "1.0.9"))
        #expect(!AppRelease.isNewer("v1.0.4", than: "1.0.4"))
        #expect(!AppRelease.isNewer("v1.0.3", than: "1.0.4"))
        #expect(AppRelease.isNewer("1.1", than: "1.0.4"))
    }

    @Test func notesDropTheBannerAndInstallSteps() {
        let body = "<img src=\"banner.svg\">\r\n\r\n## Top Features\r\n\r\n- **Bold** and `code`.\r\n\r\n## Install\r\n\r\n<p>buttons</p>"
        #expect(AppRelease.readableNotes(body) == "## Top Features\n\n- **Bold** and `code`.")
        #expect(AppRelease.readableNotes("<img>\n\n").isEmpty)
    }

    @Test func notesSplitAtHeadingsKeepingOnlyWebLinks() {
        let notes = "Intro\n\n## Top Features\n\n- **Fast** [site](https://a.com) [bad](javascript:alert(1))\n- Two\n\n## Changelog\n\n- Fixed."
        let sections = AppRelease.sections(of: notes)
        #expect(sections.map { $0.heading } == [nil, "Top Features", "Changelog"])
        #expect(String(sections[0].body.characters) == "Intro")
        #expect(String(sections[1].body.characters) == "• Fast site bad\n• Two")
        #expect(sections[1].body.runs.compactMap { $0.link?.absoluteString } == ["https://a.com"], "a script link is dropped")
        #expect(String(sections[2].body.characters) == "• Fixed.")
        #expect(AppRelease.sections(of: "## Only\n\n- One").map { $0.heading } == ["Only"])
        let bare = AppRelease.sections(of: "Changes: https://b.com/c...d.")[0].body
        #expect(String(bare.characters) == "Changes: https://b.com/c...d.")
        #expect(bare.runs.compactMap { $0.link?.absoluteString } == ["https://b.com/c...d"], "a bare address links, without the full stop")
    }
}
