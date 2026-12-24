import Foundation
import Testing
@testable import YTMCore

/// Monochrome's answers as its own client reads them, trimmed to the fields read
// Serialised, as notes, misses and the rest are shared by the whole run
@Suite(.serialized) struct MonochromeTests {
    private let search = #"""
        {"tracks":[
        {"playable":false,"trackId":"1","title":"Eastside","artistNames":["benny blanco"],"duration":173000},
        {"playable":true,"trackId":"x:CvYk8qA7Rg9ctaeBzs08OVABQSVc_lIoufUEI_Dg3Xg","title":"Eastside","artistNames":["benny blanco","Halsey","Khalid"],"duration":173000,"explicit":false},
        {"trackId":86474019,"title":"Eastside","artistNames":["benny blanco"],"duration":173000,"explicit":true},
        {"id":"99","title":"Eastside (Live)","artists":[{"displayName":"benny blanco"},{"name":"Halsey"}],"duration":190},
        {"trackId":"../x","title":"Eastside","artistNames":["benny blanco"],"duration":173000},
        {"trackId":"7","title":"Eastside","artistNames":[" "],"duration":173000}
        ]}
        """#

    private let eastside = "x:CvYk8qA7Rg9ctaeBzs08OVABQSVc_lIoufUEI_Dg3Xg"

    private func track(_ title: String = "Eastside", duration: Int? = 174, explicit: Bool = false) -> Track {
        Track(
            id: "v", title: title, artists: [ArtistRef(id: nil, name: "benny blanco"), ArtistRef(id: nil, name: "Halsey")],
            duration: duration, isExplicit: explicit
        )
    }

    @Test func readsSearchRows() throws {
        let rows = try Monochrome.candidates(in: Data(search.utf8))
        #expect(rows.map(\.id) == [eastside, "86474019", "99"], "unplayable, path-like and artistless rows dropped, a number id kept")
        #expect(rows.first?.artist == "benny blanco, Halsey, Khalid")
        #expect(rows.first?.duration == 173, "milliseconds")
        #expect(rows.last?.duration == 190, "seconds from an older answer")
        #expect(rows.last?.artist == "benny blanco, Halsey", "either artist shape")
        #expect(try Monochrome.candidates(in: Data(#"{"tracks":[]}"#.utf8)).isEmpty, "a real miss")
    }

    @Test func anAnswerThatIsNoSearchsIsNoMiss() {
        #expect(throws: YTMError.self) { try Monochrome.candidates(in: nil) }
        #expect(throws: YTMError.self) { try Monochrome.candidates(in: Data("<html>".utf8)) }
        #expect(throws: YTMError.self) { try Monochrome.candidates(in: Data(#"{"error":"busy"}"#.utf8)) }
    }

    @Test func matchesOnlyTheSameRecording() throws {
        let rows = try Monochrome.candidates(in: Data(search.utf8))
        #expect(Monochrome.match(track(), in: rows) == nil, "not marked explicit may be unknown, so rows that disagree give none")
        #expect(Monochrome.match(track(explicit: true), in: rows) == "86474019", "explicit for an explicit one")
        let unsaid = Monochrome.Candidate(id: "unsaid", title: "Eastside", artist: "benny blanco", duration: 173, explicit: nil)
        #expect(Monochrome.match(track(), in: [rows[0], unsaid]) == nil, "a row that doesn't say disagrees too")
        #expect(Monochrome.match(track(), in: [unsaid]) == nil, "nor is one alone taken as clean")
        #expect(Monochrome.match(track(), in: rows.filter { $0.explicit == false }) == eastside, "rows that all agree")
        #expect(Monochrome.match(track(), in: rows.filter { $0.explicit == true }) == nil, "never explicit for an unmarked song")
        #expect(Monochrome.match(track("Eastside (Live)", duration: 190, explicit: true), in: rows) == nil, "unsaid isn't taken as explicit")
        let live = Monochrome.Candidate(id: "live", title: "Eastside (Live)", artist: "benny blanco", duration: 190, explicit: true)
        #expect(Monochrome.match(track("Eastside (Live)", duration: 190, explicit: true), in: rows + [live]) == "live", "its version too")
        #expect(Monochrome.match(track(explicit: true), in: [unsaid]) == nil, "nor is a row that doesn't say, for an explicit song")
        #expect(Monochrome.match(track(duration: 180), in: rows) == nil, "another length")
        #expect(Monochrome.match(track(duration: nil), in: rows) == nil, "no length, no match")
        #expect(Monochrome.match(track("Westside"), in: rows) == nil)
    }

    @Test func takesTheWholeVersionAndTheNearestLength() throws {
        let rows = try Monochrome.candidates(in: Data(#"""
            {"tracks":[
            {"trackId":"club","title":"Eastside (Club Mix)","artistNames":["benny blanco"],"duration":174000,"explicit":false},
            {"trackId":"far","title":"Eastside","artistNames":["benny blanco"],"duration":176500,"explicit":false},
            {"trackId":"near","title":"Eastside","artistNames":["benny blanco"],"duration":174500,"explicit":false},
            {"trackId":"remaster","title":"Eastside - 2021 Remaster","artistNames":["benny blanco"],"duration":174000,"explicit":false}
            ]}
            """#.utf8))
        #expect(Monochrome.match(track(), in: rows) == "near", "the closest length of those that pass")
        #expect(Monochrome.match(track("Eastside (Radio Edit)"), in: rows) == nil, "another mix though both are versions")
        #expect(Monochrome.match(track("Eastside (Club Mix)"), in: rows) == "club")
        #expect(Monochrome.match(track("Eastside (Remastered)"), in: rows) == nil, "a remaster only for that remaster")
        #expect(!LyricsMatch.sameTitle("Señorita ft. Lizzo - Acoustic", "Señorita"), "a version after a bare credit")
        #expect(LyricsMatch.sameTitle("Señorita feat. Lizzo", "Señorita"), "the credit alone")
    }

    @Test func readsStreamInfoAsTheEngineWould() throws {
        // 44.1 kHz, 16-bit stereo, 7_673_400 samples: 174 s
        func head(
            rate: Int = 44_100, channels: Int = 2, bits: Int = 16, samples: Int64 = 7_673_400, block: UInt8 = 0x80,
            minBlock: Int = 4_096, maxBlock: Int = 4_096, maxFrame: Int = 14_000
        ) -> Data {
            var bytes = Array("fLaC".utf8) + [block, 0, 0, 34] + [UInt8](repeating: 0, count: 34)
            bytes[8] = UInt8(minBlock >> 8 & 0xFF)
            bytes[9] = UInt8(minBlock & 0xFF)
            bytes[10] = UInt8(maxBlock >> 8 & 0xFF)
            bytes[11] = UInt8(maxBlock & 0xFF)
            bytes[15] = UInt8(maxFrame >> 16 & 0xFF)
            bytes[16] = UInt8(maxFrame >> 8 & 0xFF)
            bytes[17] = UInt8(maxFrame & 0xFF)
            bytes[18] = UInt8(rate >> 12 & 0xFF)
            bytes[19] = UInt8(rate >> 4 & 0xFF)
            bytes[20] = UInt8((rate & 0x0F) << 4 | (channels - 1) << 1 | (bits - 1) >> 4)
            bytes[21] = UInt8(((bits - 1) & 0x0F) << 4) | UInt8(samples >> 32 & 0x0F)
            for index in 0..<4 { bytes[22 + index] = UInt8(samples >> (24 - 8 * index) & 0xFF) }
            return Data(bytes)
        }
        func outcome(_ data: Data) -> Monochrome.Outcome? {
            do { _ = try Monochrome.head(in: data) } catch { return Monochrome.outcome(of: error) }
            return nil
        }
        let cd = try Monochrome.head(in: head())
        #expect(cd == Monochrome.Head(rate: 44_100, channels: 2, bits: 16, samples: 7_673_400) && cd.seconds == 174)
        #expect(try Monochrome.head(in: head(rate: 96_000, bits: 24, samples: 1 << 33)).seconds == Double(1 << 33) / 96_000, "the top bits")
        #expect(try Monochrome.head(in: head(rate: 192_000, bits: 24)).rate == 192_000)
        #expect(outcome(head(rate: 192_001)) == .unsupported)
        #expect(outcome(head(rate: 384_000)) == .unsupported, "above 192 kHz")
        #expect(try Monochrome.head(in: head(channels: 1, bits: 20)).bits == 20)
        #expect(outcome(head(block: 4)) == .notFLAC, "not STREAMINFO")
        #expect(outcome(head().prefix(41)) == .notFLAC, "cut short")
        #expect(outcome(Data("ID3".utf8) + head()) == .notFLAC, "an ID3 tag first")
        #expect(outcome(Data("OggS".utf8) + head().dropFirst(4)) == .notFLAC)
        #expect(outcome(head(samples: 0)) == .unsupported, "length unknown")
        #expect(outcome(head(rate: 0)) == .unsupported)
        #expect(outcome(head(rate: 7_999)) == .unsupported)
        #expect(outcome(head(rate: 655_350)) == .unsupported)
        #expect(outcome(head(channels: 6)) == .unsupported, "surround")
        #expect(outcome(head(bits: 8)) == .unsupported)
        #expect(outcome(head(bits: 32)) == .unsupported)
        #expect(outcome(head(maxBlock: 65_535)) == .unsupported, "a block AudioToolbox won't decode")
        #expect(outcome(head(minBlock: 8, maxBlock: 8)) == .unsupported)
        #expect(outcome(head(minBlock: 4_608, maxBlock: 4_096)) == .unsupported)
        #expect(outcome(head(minBlock: 8)) == .unsupported)
        #expect(outcome(head(maxFrame: 70_000)) == .unsupported)

        // 174 s of CD audio is 30_693_600 bytes as PCM
        #expect(cd.fits(18_000_000) && cd.fits(30_693_600 + 8 << 20))
        #expect(cd.fits(3_069_360) && !cd.fits(3_069_359), "a tenth of the PCM at least")
        #expect(!cd.fits(30_693_600 + 613_872 + 8 << 20 + 1), "no hiding anything else in it")
        #expect(!cd.fits(4_000_000_000))
    }

    @Test func takesTheAudioOnlyFromAPublicName() {
        func lossless(_ address: String) -> Bool { URL(string: address).map(HTTP.isLosslessStream) ?? false }
        let accepted = [
            "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/a.flac?X-Amz-Signature=abc",
            "https://tracks.monochrome.st/a.flac",
            "https://monochrome.st/a.flac",
            "https://CDN.Example-Host.com/a.flac",
            "https://a.b.c.d.example.org:443/a.flac",
        ]
        let refused = [
            "https://2130706433/", "https://0x7f.1/", "https://0x7f000001/", "https://0177.0.0.1/", "https://127.1/",
            "https://[::1]/", "https://[::ffff:127.0.0.1]/", "https://127.0.0.1/", "https://192.168.1.1/a.flac",
            "https://router.local/", "https://localhost/", "https://a.localhost/", "https://foo/", "https://nas.home.arpa/",
            "https://printer.lan/", "https://db.internal/", "https://x.corp/", "https://x.home/", "https://x.intranet/", "https://x.test/",
            "https://x.invalid/", "https://x.example/", "https://abc.onion/", "https://cdn.example.com./a.flac", "https://a..com/",
            "https://-a.com/", "https://a-.com/", "https://a_b.com/", "https://xn--e1afmkfd.xn--p1ai/",
            "https://user@cdn.example.com/", "https://user:pass@cdn.example.com/", "https://cdn.example.com:8443/",
            "http://cdn.example.com/a.flac", "ftp://cdn.example.com/a.flac", "wss://cdn.example.com/",
            "https://rr1---sn-abc.googlevideo.com/videoplayback", "https://music.youtube.com/", "https://youtube.com/",
            "https://i.ytimg.com/a.jpg", "https://lrclib.net/a", "https://api.github.com/a",
            "https://" + String(repeating: "a.", count: 126) + "com/", "https://%6c%6f%63%61%6c%68%6f%73%74/", "https://[fe80::1%25en0]/",
            "https://127。0。0。1/", "https://LOCALHOST./",
        ]
        for address in accepted { #expect(lossless(address), "\(address)") }
        for address in refused { #expect(!lossless(address), "\(address)") }
        // shortcut: a public name that resolves to a private address passes, which only TLS's own trust then stops
        #expect(lossless("https://127.0.0.1.nip.io/"))
    }

    @Test func refusesAddressesOffTheInternetAtLarge() async {
        let reachable = [
            "104.16.123.96", "8.8.8.8", "1.1.1.1", "172.15.255.255", "172.32.0.1", "100.63.255.255", "100.128.0.1", "192.169.0.1",
            "2606:4700::6810:7b60", "2001:4860:4860::8888", "64:ff9b::808:808", "::ffff:8.8.8.8", "2002:808:808::1",
        ]
        let unreachable = [
            "0.0.0.0", "0.1.2.3", "10.0.0.1", "127.0.0.1", "127.255.255.254", "169.254.169.254", "172.16.0.1", "172.31.255.255",
            "192.168.1.1", "100.64.0.1", "100.127.255.255", "224.0.0.251", "239.255.255.250", "255.255.255.255", "240.0.0.1",
            "198.18.0.1", "192.0.2.1", "198.51.100.1", "203.0.113.1", "192.0.0.1",
            "::", "::1", "fe80::1", "fe80::1%en0", "fec0::1", "fc00::1", "fd12:3456::1", "ff02::fb", "::ffff:127.0.0.1",
            "::ffff:192.168.0.1", "::127.0.0.1", "64:ff9b::a00:1", "64:ff9b::7f00:1", "64:ff9b:1::a00:1", "2002:c0a8:101::1",
            "2001:0:4136:e378::1", "2001:db8::1", "100::1", "not an address", "", "1.2.3", "::ffff:999.1.1.1",
        ]
        for address in reachable { #expect(HTTP.isPublicAddress(address), "\(address)") }
        for address in unreachable { #expect(!HTTP.isPublicAddress(address), "\(address)") }
        #expect(!HTTP.isPublic([1, 2, 3]), "neither length")
        let loopback = await HTTP.addresses(of: "localhost", within: .seconds(2))
        #expect(loopback?.isEmpty == false && loopback?.allSatisfy(HTTP.isPublic) == false, "localhost resolves privately")
    }

    @Test func resolvesTheAudioAgainstTheAPI() {
        func answer(_ address: String, exp: String = "null") -> Data { Data(#"{"url":"\#(address)","quality":"lossless","exp":\#(exp)}"#.utf8) }
        func url(_ address: String) -> String? { (try? Monochrome.link(in: answer(address)))?.url.absoluteString }
        func outcome(_ address: String) -> Monochrome.Outcome? {
            do { _ = try Monochrome.link(in: answer(address)) } catch { return Monochrome.outcome(of: error) }
            return nil
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func expiry(_ exp: String) -> Date? { try? Monochrome.link(in: answer("/a", exp: exp), now: now).expiry }
        func refused(_ exp: String) -> Monochrome.Outcome? {
            do { _ = try Monochrome.link(in: answer("/a", exp: exp), now: now) } catch { return Monochrome.outcome(of: error) }
            return nil
        }
        #expect(expiry("1800000300") == Date(timeIntervalSince1970: 1_800_000_300))
        #expect(refused("1") == .expired, "already past")
        #expect(refused("1800000170") == .expired, "too soon to load before it runs out")
        #expect(expiry("1800000180") != nil)
        #expect(expiry("1800000300000") == Date(timeIntervalSince1970: 1_800_010_800), "no further than three hours")
        #expect(expiry("\"soon\"") == nil)
        #expect(expiry("\"nan\"") == nil && refused("\"nan\"") == nil && expiry("\"inf\"") == nil, "read as no expiry, never past the bounds")
        #expect(expiry("null") == nil)
        #expect(url("/v2/stream/abc?t=1") == "https://conductor.monochrome.st/v2/stream/abc?t=1", "relative to the API")
        #expect(url("https://a.r2.cloudflarestorage.com/a.flac") == "https://a.r2.cloudflarestorage.com/a.flac")
        #expect(url("//127.0.0.1/a.flac") == nil, "a relative address to another host")
        #expect(outcome("https://localhost/a.flac") == .hostNotAllowed)
        #expect(outcome("") == .unreadable)
    }

    @Test func tellsWhatWentWrong() {
        defer { Monochrome.reset() }
        #expect(Monochrome.outcome(of: YTMError(status: 401)) == .refused)
        #expect(Monochrome.outcome(of: YTMError(status: 429)) == .rateLimited)
        #expect(Monochrome.outcome(of: YTMError(status: 500)) == .unreadable)
        #expect(Monochrome.outcome(of: YTMError.blocked) == .hostNotAllowed)
        #expect(Monochrome.outcome(of: URLError(.timedOut)) == .unreachable)
        #expect(Monochrome.outcome(of: Monochrome.Stop(outcome: .notFLAC)) == .notFLAC)
        #expect(Monochrome.Outcome.notFLAC.isMiss && !Monochrome.Outcome.noRanges.isMiss, "a file Monochrome can't serve isn't asked again")
        #expect(Monochrome.Outcome.noRanges.rests && !Monochrome.Outcome.checking.rests, "the pass backs off by itself")
        #expect(Monochrome.Outcome.failedToPlay.isMiss && !Monochrome.Outcome.failedToPlay.rests, "one bad file rests nothing")
        #expect(Monochrome.Outcome.wrongSize.isMiss && !Monochrome.Outcome.wrongSize.rests)
        #expect(Monochrome.Outcome.unsupported.isMiss && !Monochrome.Outcome.unsupported.rests)
        #expect(Monochrome.Outcome.stalled.rests && !Monochrome.Outcome.expired.rests && !Monochrome.Outcome.cutOff.rests)
        #expect(Monochrome.Outcome.noMatch.missLasts == .seconds(30 * 60))
        #expect(Monochrome.Outcome.expired.missLasts == .seconds(5 * 60), "a link that ran out is tried again soon")
        #expect((Monochrome.Outcome.failedToPlay.missLasts ?? Duration.zero) > Duration.seconds(7 * 24 * 60 * 60), "the run")
        #expect(Monochrome.Outcome.checking.missLasts == nil)
        Monochrome.note(.otherLength, for: "test-miss")
        Monochrome.note(.resting, for: "test-miss")
        Monochrome.note(.guess, for: "test-miss")
        #expect(Monochrome.outcome(for: "test-miss") == .otherLength, "a miss outlasts later notes")
        Monochrome.note(.wrongSize, for: "test-miss")
        #expect(Monochrome.outcome(for: "test-miss") == .wrongSize)
        #expect(Monochrome.note(.lossless, for: "test-miss") && Monochrome.misses("test-miss"), "a copy found meanwhile isn't played")
        #expect(Monochrome.note(.expired, for: "test-miss"), "nor is a month's miss cut to minutes")
        #expect(Monochrome.outcome(for: "test-miss") == .wrongSize)
        #expect(!Monochrome.note(.expired, for: "test-short") && !Monochrome.note(.failedToPlay, for: "test-short"), "a longer miss replaces a shorter")
        #expect(Monochrome.outcome(for: "test-short") == .failedToPlay)
        #expect(Monochrome.outcome(of: HTTP.NotPublic()) == .notPublic && Monochrome.Outcome.notPublic.rests)
        #expect(Monochrome.Outcome.notPublic.failedAfterProbe, "a host re-pointed each time rests longer")
        #expect(Monochrome.Outcome.cutOff.failedAfterProbe && !Monochrome.Outcome.expired.failedAfterProbe && !Monochrome.Outcome.notFLAC.failedAfterProbe)
        Monochrome.playedThrough()
        let rested = Monochrome.restingUntil
        Monochrome.note(.cutOff, for: "test-streak-1")
        Monochrome.note(.cutOff, for: "test-streak-2")
        Monochrome.note(.cutOff, for: "test-streak-1")
        #expect(Monochrome.restingUntil == rested, "two in a row, a miss kept not counted again")
        Monochrome.note(.cutOff, for: "test-streak-3")
        #expect(Monochrome.restingUntil > rested, "three files failing in a row rest Monochrome")
        for id in ["test-streak-4", "test-streak-5", "test-streak-6"] { Monochrome.note(.cutOff, for: id) }
        #expect(Monochrome.restingUntil > .now + .seconds(29 * 60), "a second streak rests far longer")
        Monochrome.note(.cutOff, for: "test-streak-8", counts: false)
        Monochrome.note(.unreachable, for: "test-streak-7")
        #expect(Monochrome.restingUntil > .now + .seconds(29 * 60), "a short rest never cuts a long one")
        Monochrome.reset()
        #expect(!Monochrome.misses("test-miss") && Monochrome.restingUntil <= .now, "turned on again, nothing from before")
        Monochrome.note(.wrongSize, for: "test-kept")
        #expect(Monochrome.note(.audioUnreachable, for: "test-kept") && Monochrome.restingUntil > .now, "a kept miss still rests the host")
        Monochrome.reset()
        #expect(!Monochrome.note(.late, for: "test-late") && Monochrome.restingUntil <= .now, "given up at the grace rests nothing")
        #expect(Monochrome.outcome(for: "test-late") == .late)
    }

    @Test func reachesMonochromeOnlyOnItsOwnRequests() throws {
        let api = try #require(URL(string: "https://conductor.monochrome.st/catalog/search/tracks"))
        #expect(!HTTP.isAllowed(api), "no other site's redirect or answer may lead there")
        #expect(HTTP.isAllowed(api, allowing: Monochrome.host))
    }

    @Test func readsTheLengthFromTheFirstSlice() {
        #expect(Monochrome.length(inContentRange: "bytes 0-41/31457280") == 31_457_280)
        #expect(Monochrome.length(inContentRange: "bytes 0-41/*") == nil)
        #expect(Monochrome.length(inContentRange: "bytes 42-83/31457280") == nil)
        #expect(Monochrome.length(inContentRange: "bytes 0-41/40") == nil)
        #expect(Monochrome.length(inContentRange: "bytes 0-99/31457280") == nil, "not the slice asked")
        #expect(Monochrome.length(inContentRange: "bytes 0-41/31457280x") == nil)
        #expect(Monochrome.length(inContentRange: "bytes 0-41/+31457280") == nil, "only digits, as the engine reads it")
        #expect(Monochrome.length(inContentRange: "bytes 0-41/1073741824") == 1 << 30)
        #expect(Monochrome.length(inContentRange: "bytes 0-41/1073741825") == nil, "over a gigabyte")
        #expect(Monochrome.length(inContentRange: nil) == nil)
    }

    @Test func readsTheSession() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let held = try #require(Monochrome.saved(fromAnswer: Data(#"{"session":"abc","expires":1003600}"#.utf8), now: now))
        #expect(held.jwt == "abc" && held.expiry == Date(timeIntervalSince1970: 1_003_600))
        let none = try #require(Monochrome.saved(fromAnswer: Data(#"{"session":""}"#.utf8), now: now))
        #expect(none.jwt.isEmpty && none.expiry == now + 40 * 60, "none needed, asked again later")
        #expect(Monochrome.saved(fromAnswer: Data(#"{"error":"bad token"}"#.utf8), now: now) == nil)
        let week = try #require(Monochrome.saved(fromAnswer: Data(#"{"session":"abc","expires":1604800}"#.utf8), now: now))
        #expect(week.expiry == Date(timeIntervalSince1970: 1_604_800), "kept for as long as Monochrome honours it")
        let forever = try #require(Monochrome.saved(fromAnswer: Data(#"{"session":"abc","expires":1e15}"#.utf8), now: now))
        #expect(forever.expiry == now + 30 * 24 * 60 * 60, "but no longer than a month")
        #expect(Monochrome.saved(fromAnswer: Data(#"{"session":"abc","expires":1000600}"#.utf8), now: now) == nil, "about to lapse, so refused")
        #expect(Monochrome.saved(fromAnswer: Data(#"{"session":"abc","expires":1}"#.utf8), now: now) == nil, "lapsed")
        #expect(Monochrome.saved(fromAnswer: Data(#"{"session":"abc","expires":1000601}"#.utf8), now: now) != nil)
        #expect(Monochrome.saved(fromAnswer: Data(#"{"session":"abc","expires":"nan"}"#.utf8), now: now)?.expiry == now + 40 * 60, "no sane expiry")
    }

    /// Lossless is off unless turned on, which no test does, so the real pass and Keychain are never touched
    @Test func asksNothingWhileOff() async throws {
        let fetch: Monochrome.Fetch = { _ in
            Issue.record("asked Monochrome with Lossless off")
            return nil
        }
        let answer = await Monochrome.lookUp(track(), sessions: { "session" }, fetch: fetch)
        #expect(answer.found == nil && answer.outcome == nil, "a session to hand and still nothing asked or kept")
        let request = URLRequest(url: try #require(URL(string: "https://conductor.monochrome.st/session")))
        await #expect(throws: Monochrome.Withheld.self) { try await Monochrome.gated(fetch)(request) }
    }
}
