import Foundation
import Testing
@testable import YTMCore

@Suite struct PremiumResolverTests {
    private func format(_ itag: Int, _ mime: String, _ bitrate: Int, url: String? = "https://a", cipher: String? = nil) throws -> Format {
        var json: [String: Any] = ["itag": itag, "mimeType": mime, "bitrate": bitrate]
        json["url"] = url
        json["signatureCipher"] = cipher
        return try #require(Format(json: JSON(json)))
    }

    @Test func choosesPremiumFormatsFirst() throws {
        let opus = #"audio/webm; codecs="opus""#
        let free = try format(251, opus, 140_000)
        let premiumOpus = try format(774, opus, 260_000)
        let premiumAAC = try format(141, #"audio/mp4; codecs="mp4a.40.2""#, 260_000)
        func itag(_ choice: PremiumResolver.Choice) -> Int? {
            if case .play(let format) = choice { format.itag } else { nil }
        }
        let all = [free, premiumAAC, premiumOpus], no774 = [free, premiumAAC], onlyFree = [free]

        #expect(itag(PremiumResolver.choose(all, signedIn: true, anyFormat: false, maxKbps: nil)) == 774)
        #expect(itag(PremiumResolver.choose(no774, signedIn: true, anyFormat: false, maxKbps: nil)) == 141, "Premium AAC over free Opus")
        #expect(PremiumResolver.choose(onlyFree, signedIn: true, anyFormat: false, maxKbps: nil) == .notPremium)
        #expect(itag(PremiumResolver.choose(onlyFree, signedIn: true, anyFormat: true, maxKbps: nil)) == 251,
                "a known Premium account plays the free one from the same answer")
        #expect(itag(PremiumResolver.choose(all, signedIn: true, anyFormat: true, maxKbps: 192)) == 251, "a cap goes to the free formats")
        #expect(itag(PremiumResolver.choose(onlyFree, signedIn: false, anyFormat: false, maxKbps: nil)) == 251, "signed out takes what there is")
        #expect(PremiumResolver.choose([], signedIn: false, anyFormat: true, maxKbps: nil) == .noAudio)
    }

    @Test func skipsAPremiumDubForTheFreeOriginal() throws {
        func track(_ itag: Int, isDefault: Bool, _ xtags: String) throws -> Format {
            try #require(Format(json: JSON([
                "itag": itag, "url": "https://a", "mimeType": #"audio/webm; codecs="opus""#, "bitrate": 140_000,
                "audioTrack": ["audioIsDefault": isDefault], "xtags": xtags,
            ] as [String: Any])))
        }
        let formats = try [track(774, isDefault: true, "acont=dubbed-auto"), track(251, isDefault: true, "acont=dubbed-auto"),
                           track(251, isDefault: false, "acont=original")]
        #expect(PremiumResolver.choose(formats, signedIn: true, anyFormat: false, maxKbps: nil) == .notPremium, "no Premium original")
        guard case .play(let chosen) = PremiumResolver.choose(formats, signedIn: true, anyFormat: true, maxKbps: nil) else {
            Issue.record("nothing chosen")
            return
        }
        #expect(chosen.xtags == "acont=original")
    }

    @Test func unscramblesCipheredAndPlainURLs() async throws {
        let player = try PlayerScript(id: "test", signatureTimestamp: 1, code: trimmed(testPlayer))
        let opus = #"audio/webm; codecs="opus""#
        let ciphered = try format(774, opus, 260_000, url: nil, cipher: "s=x%2Fy%2B&sp=sig&url=https%3A%2F%2Fr1---sn-a.googlevideo.com%2Fvideoplayback%3Fitag%3D774%26n%3Dabc%26lmt%3D1")
        let url = try await PremiumResolver.unscramble(ciphered, with: player)
        #expect(url.host() == "r1---sn-a.googlevideo.com")
        #expect(url.query() == "itag=774&n=cba&lmt=1&sig=%2By%2Fx")

        let plain = try format(251, opus, 140_000, url: "https://r2---sn-b.googlevideo.com/videoplayback?n=xyz&itag=251")
        #expect(try await PremiumResolver.unscramble(plain, with: player).query() == "n=zyx&itag=251")

        let elsewhere = try format(251, opus, 140_000, url: "https://example.com/videoplayback?n=xyz")
        await #expect(throws: YTMError.self) { try await PremiumResolver.unscramble(elsewhere, with: player) }
    }

    @Test func decodesFormFields() {
        #expect(PremiumResolver.formFields("s=a%3Db+c&sp=sig&flag") == ["s": "a=b c", "sp": "sig", "flag": ""])
    }
}

@Suite(.serialized) struct PremiumResolverNetworkTests: StubbedSuite {
    static let stub = StubLog()
    private let session = StubServer<PremiumResolverNetworkTests>.session

    private func premiumPayload() -> Data {
        Data(#"""
            {"playabilityStatus":{"status":"OK"},
             "streamingData":{"adaptiveFormats":[
               {"itag":774,"url":"https://r1.googlevideo.com/videoplayback?itag=774","mimeType":"audio/webm; codecs=\"opus\"","bitrate":260000}
             ]},
             "playbackTracking":{"videostatsPlaybackUrl":{"baseUrl":"https://s.youtube.com/api/stats/playback?ns=yt"}}}
            """#.utf8)
    }

    @Test func wantTrackingFalseOmitsTrackingMaskAndSkipsPlayTrackings() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-prem-track-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let auth = try await signedInAuth()
        let login = await PlayReport.login(auth)
        let tube = InnerTube(auth: auth, store: FileStore(directory: dir), session: session)
        let player = try PlayerScript(id: "test", signatureTimestamp: 1, code: trimmed(testPlayer))
        let resolver = PremiumResolver(innerTube: tube, player: player)

        Self.stub.reset([
            .init(status: 200, headers: [:], body: premiumPayload()),
            .init(status: 200, headers: [:], body: premiumPayload()),
        ])
        let noTrackID = "notrack-\(UUID().uuidString)"
        let trackID = "tracked-\(UUID().uuidString)"
        _ = try await resolver.resolve(videoId: noTrackID, signedIn: true, anyFormat: false, maxKbps: nil, wantTracking: false)
        _ = try await resolver.resolve(videoId: trackID, signedIn: true, anyFormat: false, maxKbps: nil, wantTracking: true)

        let masks = Self.stub.seenRequests.withLock { $0.map { $0.value(forHTTPHeaderField: "X-Goog-FieldMask") } }
        #expect(masks == [
            InnerTube.addingVisitorData(to: PlayerResponse.premiumFormatMask),
            InnerTube.addingVisitorData(to: PlayerResponse.premiumFieldMask),
        ])
        let untracked = PlayTrackings.shared.withLock { $0.take(videoId: noTrackID, login: login, at: .now) }
        let tracked = PlayTrackings.shared.withLock { $0.take(videoId: trackID, login: login, at: .now) }
        #expect(untracked == nil)
        #expect(tracked != nil)
        await auth.signOut()
    }

    @Test func networkErrorOnFirstWebClientSkipsWebCreator() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-prem-offline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let auth = try await signedInAuth()
        Self.stub.reset([.init(status: 0, headers: [:], body: Data(), error: URLError(.timedOut))])
        let tube = InnerTube(auth: auth, store: FileStore(directory: dir), session: session)
        let player = try PlayerScript(id: "test", signatureTimestamp: 1, code: trimmed(testPlayer))
        let resolver = PremiumResolver(innerTube: tube, player: player)

        let error = await #expect(throws: YTMError.self) {
            try await resolver.resolve(videoId: "vid1", signedIn: true, anyFormat: false, maxKbps: nil)
        }
        #expect(error?.kind == .network)
        let attemptCount = Self.stub.seenRequests.withLock(\.count)
        #expect(attemptCount == 1, "does not retry webCreator on dead network")
        await auth.signOut()
    }
}
