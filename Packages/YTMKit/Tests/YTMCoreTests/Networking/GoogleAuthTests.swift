import Foundation
import Synchronization
import Testing
@testable import YTMCore

@Suite struct GoogleAuthTests {
    @Test func buildsSAPISIDAuthorization() {
        let cookie = "SID=a; SAPISID=abc; __Secure-3PAPISID=def"
        let auth = GoogleAuth.authorization(cookie: cookie, origin: "https://music.youtube.com", time: 1_700_000_000)
        // sha1("1700000000 abc https://music.youtube.com").
        #expect(auth == "SAPISIDHASH 1700000000_2f3ec011e870f3fbd0238c090c2062c208cead32 "
            + "SAPISID3PHASH 1700000000_b38b56d67b7362e62fd452ce74b55b7cce306020")
        #expect(GoogleAuth.authorization(cookie: "SID=a", origin: "https://x", time: 0) == nil)
        #expect(GoogleAuth.authorization(cookie: "__Secure-3PAPISID=def", origin: "https://x", time: 1)?.hasPrefix("SAPISIDHASH 1_") == true,
                "SAPISIDHASH falls back to the 3P cookie")
    }

    private func cookie(_ name: String, _ value: String, _ domain: String, expires: Date? = nil) throws -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: "/"]
        if let expires { properties[.expires] = expires }
        return try #require(HTTPCookie(properties: properties))
    }

    @Test func keepsOnlyEssentialGoogleAndYouTubeCookiesOnce() throws {
        let header = try #require(GoogleAuth.cookieHeader([
            try cookie("SAPISID", "g", ".google.com"),
            try cookie("SAPISID", "y", ".youtube.com"),
            try cookie("HSID", "h", "accounts.google.com"),
            try cookie("__Secure-1PSIDTS", "ts1", ".youtube.com"),
            try cookie("SOCS", "consent", ".youtube.com"),
            try cookie("TRACK", "t", ".example.com"),
            try cookie("OLD", "o", ".youtube.com", expires: .distantPast),
            try cookie("NID", "bloat", ".google.com"),
            try cookie("AEC", "bloat", ".google.com"),
            try cookie("YSC", "bloat", ".youtube.com"),
            try cookie("PREF", "bloat", ".youtube.com"),
            try cookie("GPS", "1", ".youtube.com"),
            try cookie("VISITOR_PRIVACY_METADATA", "bloat", ".youtube.com"),
        ]))
        let pairs = Set(header.components(separatedBy: "; "))
        #expect(pairs == ["SAPISID=y", "HSID=h", "__Secure-1PSIDTS=ts1", "SOCS=consent"])
        #expect(try GoogleAuth.cookieHeader([cookie("SID", "s", ".youtube.com")]) == nil, "no session cookie to sign with")
    }

    @Test func signsRequestsOnlyWhenSignedIn() async throws {
        let auth = GoogleAuth(persists: false)
        await auth.signOut()
        #expect(await auth.headers(origin: "https://music.youtube.com") == nil)
        try await auth.signIn(cookies: [try cookie("SAPISID", "abc", ".youtube.com")])
        let headers = try #require(await auth.headers(origin: "https://music.youtube.com"))
        #expect(headers["Cookie"] == "SAPISID=abc")
        #expect(headers["X-Goog-AuthUser"] == "0")
        #expect(headers["X-Origin"] == "https://music.youtube.com")
        #expect(headers["Authorization"]?.hasPrefix("SAPISIDHASH ") == true)
        await auth.signOut()
        #expect(await !auth.isSignedIn)
    }

    @Test func freshCookiesWaitAWholeIntervalToRenew() async throws {
        let auth = GoogleAuth(persists: false)
        let hour = Duration.seconds(3_600)
        try await auth.signIn(cookies: [try cookie("SAPISID", "abc", ".youtube.com")])
        #expect(await auth.renewalDue(every: hour) > .seconds(3_590))
        await auth.signOut()
        #expect(await auth.renewalDue(every: hour) == hour)
    }

    private func setCookies(_ lines: [String]) throws -> [HTTPCookie] {
        let url = try #require(URL(string: "https://music.youtube.com/"))
        // As URLSession hands over several Set-Cookie headers: joined by commas.
        return HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": lines.joined(separator: ", ")], for: url)
    }

    @Test func takesRenewedCookiesDeletesExpiredAndPrunesBloat() throws {
        let cookie = "SID=a; __Secure-1PSIDTS=old; SAPISID=s; SOCS=keep; PREF=bloat; VISITOR_PRIVACY_METADATA=bloat"
        let cookies = try setCookies([
            "__Secure-1PSIDTS=new; Domain=.youtube.com; Path=/; Secure; HttpOnly",
            "SIDCC=c; expires=Fri, 19-Nov-2099 10:00:00 GMT; path=/; domain=youtube.com",
            "SID=EXPIRED; Domain=.youtube.com; Expires=Thu, 01-Jan-1970 00:00:10 GMT",
            "SOCS=gone; Domain=.youtube.com; Max-Age=0",
            "SAPISID=gone; Domain=.youtube.com; Max-Age=0",
            "YSC=host-only; Path=/",
            "NID=z; Domain=.youtube.com",
            "AEC=z; Domain=.youtube.com",
            "GPS=1; Domain=.youtube.com",
        ])
        // SID and SOCS are removed when expired, bloat is stripped, and the sole signing cookie stays
        #expect(GoogleAuth.merge(cookie, setting: cookies, now: .now) == "__Secure-1PSIDTS=new; SAPISID=s; SIDCC=c")
        let clean = "SID=a; SAPISID=s"
        #expect(try GoogleAuth.merge(clean, setting: setCookies(["SID=a; Domain=.youtube.com"]), now: .now) == nil, "nothing changed")
        #expect(try GoogleAuth.merge(clean, setting: setCookies(["SID=; Domain=.youtube.com"]), now: .now) == "SAPISID=s", "empty value deletes non-signing cookie")
        #expect(
            try GoogleAuth.merge("SAPISID=s; __Secure-3PAPISID=p3", setting: setCookies(["SAPISID=gone; Domain=.youtube.com; Max-Age=0"]), now: .now) == "__Secure-3PAPISID=p3",
            "expired signing cookie is dropped when another login cookie remains"
        )
        #expect(
            try GoogleAuth.merge("SAPISID=s; __Secure-1PAPISID=p1", setting: setCookies(["SAPISID=gone; Domain=.youtube.com; Max-Age=0"]), now: .now) == nil,
            "sole login cookie stays even when __Secure-1PAPISID remains"
        )
        #expect(GoogleAuth.pruned("SAPISID=s; NID=big; PREF=x; YSC=y; GPS=1") == "SAPISID=s")
    }

    @Test func renewsAnIntervalAfterTheLast() {
        let now = Date(timeIntervalSince1970: 10_000)
        let hour = Duration.seconds(3_600)
        #expect(Duration.left(of: hour, since: nil, now: now) == .zero, "never renewed")
        #expect(Duration.left(of: hour, since: now.addingTimeInterval(-600), now: now) == .seconds(3_000))
        #expect(Duration.left(of: hour, since: now.addingTimeInterval(-7_200), now: now) == .zero)
        #expect(Duration.left(of: hour, since: now.addingTimeInterval(86_400), now: now) == .zero, "noted under a clock since put right")
    }

    @Test func takesOnlyTheSameLoginsCookies() async throws {
        let auth = GoogleAuth(persists: false)
        try await auth.signIn(cookies: [try cookie("SAPISID", "abc", ".youtube.com")])
        let url = try #require(URL(string: "https://music.youtube.com/youtubei/v1/browse"))
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil, headerFields: ["Set-Cookie": "SIDCC=new; Domain=.youtube.com"]
        ))
        await auth.take(response, sent: "SAPISID=xyz")
        #expect(await auth.sessionCookie == "SAPISID=abc", "another login's answer")
        let offSite = try #require(URL(string: "https://lh3.googleusercontent.com/a"))
        let redirected = try #require(HTTPURLResponse(
            url: offSite, statusCode: 200, httpVersion: nil, headerFields: ["Set-Cookie": "SIDCC=new; Domain=.youtube.com"]
        ))
        await auth.take(redirected, sent: "SAPISID=abc")
        #expect(await auth.sessionCookie == "SAPISID=abc", "an answer redirected off youtube.com")
        await auth.take(response, sent: "SAPISID=abc")
        #expect(await auth.sessionCookie == "SAPISID=abc; SIDCC=new")
        await auth.signOut()
    }

    @Test func sendsNoWatchTimeWithAnotherLoginsCookie() async throws {
        let auth = GoogleAuth(persists: false)
        try await auth.signIn(cookies: [try cookie("SAPISID", "abc", ".youtube.com")])
        #expect(await auth.sessionCookie == "SAPISID=abc", "signed in, so only the login can refuse it")
        let dir = URL.temporaryDirectory.appending(path: "ytm-watch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let api = YTMusic(auth: auth, store: FileStore(directory: dir))
        let url = try #require(URL(string: "https://s.youtube.com/api/stats/watchtime"))
        let ping = WatchTime(url: url, scheduled: [], every: 40, login: PlayReport.login("SAPISID=xyz"))
        let watched = Watched(stretches: [0...1], position: 1, elapsed: .seconds(1), paused: true, last: false)
        let refusal = await #expect(throws: YTMError.self) { try await api.reportWatchTime(ping, watched) }
        #expect(refusal?.kind == .notSignedIn, "refused before anything is sent")
        await auth.signOut()
    }

    @Test func movesTheOneOldCookieIntoTheList() throws {
        let migrated = GoogleAuth.migrated(legacy: Data("SAPISID=abc; PREF=bloat".utf8))
        let session = try #require(migrated.list.first)
        #expect(migrated.list.count == 1 && migrated.active == session.id, "still signed in as before")
        #expect(session.cookie == "SAPISID=abc" && session.page == nil && session.account == nil)
        let data = try JSONEncoder().encode(migrated)
        #expect(GoogleAuth.sessions(from: data) == migrated, "reads back as saved")
    }

    @Test func readsSavedSessionsSafely() throws {
        let (a, b) = (UUID(), UUID())
        let saved = GoogleAuth.Sessions(
            list: [
                GoogleAuth.Session(id: a, cookie: "SAPISID=a; NID=big", page: "1234"),
                GoogleAuth.Session(id: b, cookie: "SAPISID=b", page: "12\"}"),
            ],
            active: UUID()
        )
        let read = GoogleAuth.sessions(from: try JSONEncoder().encode(saved))
        #expect(read.active == a, "a lost active login falls back to the first")
        #expect(read.list.map(\.cookie) == ["SAPISID=a", "SAPISID=b"])
        #expect(read.list.map(\.page) == ["1234", nil], "a page ID that isn't digits is dropped")
        #expect(GoogleAuth.sessions(from: Data("not json".utf8)) == GoogleAuth.Sessions(), "unreadable is signed out")
    }

    @Test func aRequestCannotChangeLoginOrChannelBetweenAttempts() async throws {
        let auth = GoogleAuth(persists: false)
        let origin = "https://music.youtube.com"
        let guest = await auth.identity
        try await auth.signIn(cookies: [try cookie("SAPISID", "one", ".youtube.com")])
        let login = await auth.identity
        #expect(try await auth.headers(origin: origin, for: login) != nil)
        await #expect(throws: CancellationError.self) { try await auth.headers(origin: origin, for: guest) }
        #expect(await auth.choose(page: "98765"))
        await #expect(throws: CancellationError.self) { try await auth.headers(origin: origin, for: login) }
        let brand = await auth.identity
        try await auth.signIn(cookies: [try cookie("SAPISID", "two", ".youtube.com")])
        #expect(await auth.choose(page: "98765"))
        await #expect(throws: CancellationError.self) { try await auth.headers(origin: origin, for: brand) }
        await #expect(throws: CancellationError.self) { try await auth.lostSignIn(for: brand) }
    }

    @Test func switchesBetweenLoginsAndChannels() async throws {
        let auth = GoogleAuth(persists: false)
        try await auth.signIn(cookies: [try cookie("SAPISID", "one", ".youtube.com")])
        let first = try #require(await auth.activeID)
        try await auth.signIn(cookies: [try cookie("SAPISID", "two", ".youtube.com")])
        #expect(await auth.sessionCookie == "SAPISID=two", "the added login is active")
        #expect(await auth.choose(page: "98765"))
        #expect(await auth.identity.page == "98765")
        #expect(await !auth.choose(page: "x1"), "not a page ID")
        #expect(await auth.activate(first))
        #expect(await auth.sessionCookie == "SAPISID=one")
        #expect(await auth.identity.page == nil, "each login keeps its own channel")
        await auth.remember(Account(name: "One", handle: "@one"), for: first)
        #expect(await auth.accounts.first { $0.id == first }?.account?.name == "One", "remembered for the active login")
        await auth.signOut()
        #expect(await auth.sessionCookie == "SAPISID=two", "the other takes over")
        #expect(await auth.identity.page == "98765")
        await auth.signOut()
        #expect(await auth.accounts.isEmpty)
        #expect(await !auth.isSignedIn)
    }

    @Test func listsTheChannelsToActAs() throws {
        func item(_ name: String, page: String?, disabled: Bool = false) -> String {
            let pageToken = page.map { #",{"pageIdToken":{"pageId":"\#($0)"}}"# } ?? ""
            return #"""
            {"accountItem":{"accountName":{"simpleText":"\#(name)"},"isDisabled":\#(disabled),
            "channelHandle":{"runs":[{"text":"@\#(name)"}]},
            "accountPhoto":{"thumbnails":[{"url":"https://yt3.ggpht.com/p=s88","width":88}]},
            "serviceEndpoint":{"selectActiveIdentityEndpoint":{"supportedTokens":[{"accountStateToken":{"hasChannel":true}}\#(pageToken)]}}}}
            """#
        }
        let items = [
            item("Me", page: nil), item("Band", page: "111"),
            item("Gone", page: "222", disabled: true), item("Odd", page: "3a"),
        ].joined(separator: ",")
        let response = try JSON(data: Data(#"""
        {"actions":[{"getMultiPageMenuAction":{"menu":{"multiPageMenuRenderer":{"sections":[
        {"accountSectionListRenderer":{"contents":[{"accountItemSectionRenderer":{"contents":[\#(items)]}}]}}]}}}}]}
        """#.utf8))
        let channels = AccountChannel.list(in: response)
        #expect(channels.map(\.account.name) == ["Me", "Band"], "disabled and odd page IDs left out")
        #expect(channels.map(\.page) == [nil, "111"])
        #expect(channels.first?.account.handle == "@Me" && channels.first?.account.photo == "https://yt3.ggpht.com/p=s88-rj")
    }

    private func setCookieResponse(_ header: String, url: URL) throws -> HTTPURLResponse {
        try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Set-Cookie": header]))
    }

    @Test func debouncesCookieRotationWritesAndSkipsNonEssentialHeaders() async throws {
        let writes = Mutex(0)
        let lastSaved = Mutex<Data?>(nil)
        let save: @Sendable (Data) -> Bool = { data in
            writes.withLock { $0 += 1 }
            lastSaved.withLock { $0 = data }
            return true
        }
        // A window no slow run outlasts, so only the flush writes
        let auth = GoogleAuth(persists: false, persistDelay: .seconds(3600), saveSessions: save)
        try await auth.signIn(cookies: [try cookie("SAPISID", "abc", ".youtube.com")])
        #expect(writes.withLock { $0 } == 1, "explicit sign-in writes straight away")

        let url = try #require(URL(string: "https://music.youtube.com/youtubei/v1/browse"))
        // Non-essential tracking cookies skip HTTPCookie parsing and never schedule a write
        let bloatHeader = "YSC=xyz; Domain=.youtube.com; Path=/, GPS=1; Domain=.youtube.com; Path=/, PREF=tz=UTC; Domain=.youtube.com"
        #expect(!GoogleAuth.mayContainEssentialCookie(bloatHeader))
        #expect(!GoogleAuth.mayContainEssentialCookie("XSAPISID=abc; Domain=.youtube.com"))
        await auth.take(try setCookieResponse(bloatHeader, url: url), sent: "SAPISID=abc")
        await auth.flush()
        #expect(writes.withLock { $0 } == 1, "non-essential Set-Cookie does zero Keychain work")

        // Burst of essential cookie rotations coalesces into one debounced write
        #expect(GoogleAuth.mayContainEssentialCookie("SIDCC=v1; Domain=.youtube.com"))
        #expect(GoogleAuth.mayContainEssentialCookie("YSC=1; Path=/, __Secure-3PAPISID=abc; Domain=.youtube.com"))
        for version in 1...5 {
            await auth.take(try setCookieResponse("SIDCC=v\(version); Domain=.youtube.com; Path=/", url: url), sent: "SAPISID=abc")
        }
        #expect(writes.withLock { $0 } == 1, "rotations wait for the debounce window")
        #expect(await auth.sessionCookie == "SAPISID=abc; SIDCC=v5", "in-memory cookie updates right away")

        // Explicit flush commits immediately
        await auth.flush()
        #expect(writes.withLock { $0 } == 2)
        let flushedRaw = lastSaved.withLock { $0 }
        let flushed = try #require(flushedRaw)
        #expect(GoogleAuth.sessions(from: flushed).current?.cookie == "SAPISID=abc; SIDCC=v5")

        // Flushed or timed, a rotation is written once, leaving nothing for the timer to rewrite
        let quick = GoogleAuth(persists: false, persistDelay: .milliseconds(80), saveSessions: save)
        try await quick.signIn(cookies: [try cookie("SAPISID", "abc", ".youtube.com")])
        await quick.take(try setCookieResponse("SIDCC=v5; Domain=.youtube.com; Path=/", url: url), sent: "SAPISID=abc")
        await quick.flush()
        #expect(writes.withLock { $0 } == 4)
        try await Task.sleep(for: .milliseconds(120))
        #expect(writes.withLock { $0 } == 4, "timer was cancelled by flush")

        // Unflushed rotation commits once the debounce window elapses
        await quick.take(try setCookieResponse("SIDCC=v6; Domain=.youtube.com; Path=/", url: url), sent: "SAPISID=abc")
        #expect(await DiscordTestHarness.waitUntil { writes.withLock { $0 } == 5 })
        let persistedRaw = lastSaved.withLock { $0 }
        let persisted = try #require(persistedRaw)
        #expect(GoogleAuth.sessions(from: persisted).current?.cookie == "SAPISID=abc; SIDCC=v6")
    }

    @Test func fixedCoalesceWindowAvoidsStarvationAndRetriesFailedKeychainWrite() async throws {
        let shouldSucceed = Mutex(true)
        let writes = Mutex(0)
        let lastSaved = Mutex<Data?>(nil)
        let auth = GoogleAuth(persists: false, persistDelay: .milliseconds(60)) { data in
            writes.withLock { $0 += 1 }
            guard shouldSucceed.withLock(\.self) else { return false }
            lastSaved.withLock { $0 = data }
            return true
        }
        try await auth.signIn(cookies: [try cookie("SAPISID", "abc", ".youtube.com")])
        #expect(writes.withLock(\.self) == 1)

        let url = try #require(URL(string: "https://music.youtube.com/youtubei/v1/browse"))
        // Rotations arriving faster than the 60 ms window must still commit after the fixed window instead of starving
        for version in 1...6 {
            await auth.take(try setCookieResponse("SIDCC=s\(version); Domain=.youtube.com; Path=/", url: url), sent: "SAPISID=abc")
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(writes.withLock(\.self) >= 2, "fixed window flushes despite continuous rotations")
        await auth.flush()
        let settledRaw = lastSaved.withLock { $0 }
        let settled = try #require(settledRaw)
        #expect(GoogleAuth.sessions(from: settled).current?.cookie == "SAPISID=abc; SIDCC=s6")

        // A failed Keychain write keeps `needsPersist` armed so the next `flush()` retries
        let beforeFailure = writes.withLock(\.self)
        shouldSucceed.withLock { $0 = false }
        await auth.take(try setCookieResponse("SIDCC=retry; Domain=.youtube.com; Path=/", url: url), sent: "SAPISID=abc")
        await auth.flush()
        #expect(writes.withLock(\.self) == beforeFailure + 1)

        shouldSucceed.withLock { $0 = true }
        await auth.flush()
        #expect(writes.withLock(\.self) == beforeFailure + 2, "next flush retries after a failed Keychain write")
        let retriedRaw = lastSaved.withLock { $0 }
        let retried = try #require(retriedRaw)
        #expect(GoogleAuth.sessions(from: retried).current?.cookie == "SAPISID=abc; SIDCC=retry")
    }
}
