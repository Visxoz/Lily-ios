import Foundation
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct CachedStreamsTests {
    /// `ids` whole in the play cache, as the engine keeps them, nil asked as kept before that was recorded
    private func cache(_ ids: String..., asked: StreamAsk? = nil, in rig: Rig) throws {
        for id in ids {
            var stream = FakeMusic.stream(id)
            stream.asked = asked
            rig.audio.cached["\(id)-251"] = try JSONEncoder().encode(stream)
        }
    }

    private static let free = StreamAsk(quality: .high, premiumPath: false)
    private static let premium = StreamAsk(quality: .high, premiumPath: true)

    @Test func offlineAWholeCachedSongPlaysWithNoRequest() async throws {
        let earlier = await started()
        earlier.player.play(songs("a"))
        await earlier.settle()
        let rig = await started()
        rig.audio.cached["a-251"] = try #require(earlier.playing?.record?(), "the record the engine keeps once the file is whole")
        rig.player.downloads.follow(online: false, metered: false)
        rig.player.play(songs("a", "b"))
        await rig.settle()
        #expect(rig.playing?.cacheKey == "a-251")
        #expect(rig.player.stream?.badge == "OPUS 160")
        #expect(!rig.music.calls.contains("stream a"))
    }

    @Test func offlineSongsNotCachedAreSkippedWithNoRequest() async throws {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        _ = await started(rig)
        try cache("b", in: rig)
        rig.player.downloads.follow(online: false, metered: false)
        rig.player.play(songs("a", "b"))
        await rig.settle()
        #expect(rig.audio.played.map(\.item.cacheKey) == ["b-251"])
        #expect(!rig.music.calls.contains { $0.hasPrefix("stream") || $0.hasPrefix("premium") }, "nor Premium errors counted")
    }

    @Test(arguments: [true, false])
    func aCachedUploadPlaysOnlySignedIn(signedIn: Bool) async throws {
        let rig = Rig()
        rig.music.set { $0.signedIn = signedIn }
        _ = await started(rig)
        try cache("u", asked: Self.premium, in: rig)
        rig.player.play([Track(id: "u", title: "Upload", artists: [], isUpload: true)])
        await rig.settle()
        #expect(rig.audio.played.contains { $0.item.cacheKey == "u-251" } == signedIn)
    }

    @Test func theRecordKeepsOnlyWhatNamesTheFile() throws {
        var stream = FakeMusic.stream("a")
        stream.url = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?expire=1&ip=203.0.113.9&itag=251&clen=1000&lmt=1&sig=x"))
        stream.headers = ["User-Agent": "Lily"]
        let kept = try JSONDecoder().decode(ResolvedStream.self, from: try #require(PlayerController.record(of: stream)))
        #expect(kept.url.absoluteString == "https://rr1.googlevideo.com/videoplayback?itag=251&clen=1000&lmt=1")
        #expect(kept.headers.isEmpty && kept.itag == 251 && kept.loudnessDb == 3)
    }

    @Test func onlineACopyKeptAsAskedPlaysWithNoRequest() async throws {
        let earlier = await started()
        earlier.player.play(songs("a"))
        await earlier.settle()
        let rig = await started()
        rig.audio.cached["a-251"] = try #require(earlier.playing?.record?())
        try cache("c", asked: StreamAsk(quality: .low, premiumPath: false), in: rig)
        try cache("d", asked: StreamAsk(quality: .normal, premiumPath: false), in: rig)
        rig.music.set { $0.failing = ["a"] }
        rig.player.play(songs("a", "b"))
        await rig.settle()
        #expect(rig.playing?.cacheKey == "a-251")
        #expect(!rig.music.calls.contains { $0.hasPrefix("stream a") }, "nor a refusal since asked about")

        rig.player.play(songs("c"))
        await rig.settle()
        #expect(rig.music.calls.contains("stream c"), "kept at low quality, re-asked for high")
        rig.player.play(songs("d"))
        await rig.settle()
        #expect(rig.playing?.cacheKey == "d-251")
        #expect(!rig.music.calls.contains("stream d"), "normal and non-Premium high both pick itag 251")
    }

    @Test func cachedUploadAndVideoReplaysSkipPlayerRequests() async throws {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        _ = await started(rig)
        let upload = Track(id: "u", title: "Upload", isUpload: true)
        await rig.play([upload])
        rig.audio.cached["u-251"] = try #require(rig.playing?.record?())
        rig.music.set { $0.calls = [] }
        await rig.play([upload])
        #expect(rig.playing?.cacheKey == "u-251")
        #expect(!rig.music.calls.contains { $0.hasPrefix("premium") || $0.hasPrefix("stream") }, "upload copy replays with no request")

        try cache("v", asked: StreamAsk(quality: .normal, premiumPath: false), in: rig)
        rig.music.set { $0.calls = [] }
        await rig.play([song("v", video: true)])
        #expect(rig.playing?.cacheKey == "v-251")
        #expect(!rig.music.calls.contains { $0.hasPrefix("premium") || $0.hasPrefix("stream") }, "video normal copy serves high with no request")
    }

    @Test func signedInOnlyACopyFromThePremiumPathPlaysWithNoRequestAndThePlayStillReports() async throws {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        _ = await started(rig)
        try cache("a", "c", asked: Self.free, in: rig)
        try cache("b", asked: Self.premium, in: rig)
        await rig.play(songs("a"))
        #expect(rig.music.calls.contains("premium a"), "the Premium path may have better")
        rig.music.set { $0.calls = [] }
        await rig.play(songs("b"))
        #expect(rig.playing?.cacheKey == "b-251")
        #expect(!rig.music.calls.contains { $0.hasPrefix("premium") || $0.hasPrefix("stream") })
        #expect(rig.music.calls.contains("report b"), "the report asks for its own tracking")

        rig.player.chooser.seed(known: false, none: true)
        rig.music.set { $0.calls = [] }
        await rig.play(songs("c"))
        #expect(rig.playing?.cacheKey == "c-251")
        #expect(!rig.music.calls.contains { $0.hasPrefix("premium") || $0.hasPrefix("stream") }, "an account without Premium plays any copy")
    }

    @Test func aRetryOnTheFreeStreamSkipsTheCopy() async throws {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.premium["a"] = true
        }
        _ = await started(rig)
        await rig.play(songs("a", "b"))
        #expect(rig.playing?.cacheKey == "a-774")
        try cache("a", asked: Self.premium, in: rig)
        rig.player.handle(.failed(id: try #require(rig.playing).id, message: "Damaged."))
        await rig.settle()
        #expect(rig.player.playback.forceFree == "a")
        #expect(rig.music.calls.contains("stream a"), "streamed, as the copy may be what failed")
    }

    @Test func onlineACopyNotSayingWhatWasAskedStandsInOnlyWithoutAConnection() async throws {
        let rig = await started()
        try cache("a", "c", in: rig)
        rig.music.set { $0.unreachable = true }
        rig.player.play(songs("a", "b"))
        await rig.settle()
        #expect(rig.playing?.cacheKey == "a-251", "YouTube unreachable")

        rig.music.set {
            $0.unreachable = false
            $0.failing = ["c"]
        }
        rig.player.play(songs("c", "b"))
        await rig.settle()
        #expect(rig.playing?.cacheKey == "b-251", "a refusal is not got round")
    }

    @Test func signedInTheCachedCopyStandsInWhenPremiumGetsNoAnswer() async throws {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.unreachable = true
        }
        _ = await started(rig)
        try cache("a", in: rig)
        rig.player.play(songs("a"))
        await rig.settle()
        #expect(rig.playing?.cacheKey == "a-251")
        #expect(rig.music.calls.filter { $0.hasPrefix("premium") || $0.hasPrefix("stream") } == ["premium a"], "nor the free clients asked")
    }

    @Test func downloadsMirrorsOnlineStateOffTheMainActor() async {
        let rig = Rig()
        let downloads = rig.player.downloads
        #expect(await Task.detached { downloads.isOnline }.value == nil)
        downloads.follow(online: true, metered: false)
        #expect(await Task.detached { downloads.isOnline }.value == true)
        downloads.follow(online: false, metered: false)
        #expect(await Task.detached { downloads.isOnline }.value == false)
    }

    @Test func cachedFallbackReadsCacheAndOfflineOffTheMainActor() async throws {
        let rig = await started()
        try cache("a", in: rig)
        rig.player.downloads.follow(online: false, metered: false)
        let cached = rig.player.resolver(for: song("a"))
        let missing = rig.player.resolver(for: song("b"))
        let resolved = try await Task.detached { try await cached() }.value
        #expect(resolved.itag == 251)
        await #expect(throws: YTMError.self) {
            _ = try await Task.detached { try await missing() }.value
        }
        #expect(rig.music.calls.isEmpty)
    }

    @Test func freeAccountUploadAtHighQualityIsNotDowngradedToNormalCachedCopy() async throws {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        _ = await started(rig)
        rig.player.chooser.seed(known: false, none: true)
        try cache("u", asked: StreamAsk(quality: .normal, premiumPath: true), in: rig)
        let upload = Track(id: "u", title: "Upload", isUpload: true)

        await rig.play([upload])
        #expect(rig.music.calls.contains("premium u"), "free account upload at High resolves 256 kbps instead of reusing Normal copy")

        // Once cached at High, replays serve from cache with zero requests
        rig.audio.cached["u-251"] = try #require(rig.playing?.record?())
        rig.music.set { $0.calls = [] }
        await rig.play([upload])
        #expect(!rig.music.calls.contains { $0.hasPrefix("premium") || $0.hasPrefix("stream") })
    }

    @Test func offlineASkipGoesStraightToTheNextSongKept() async throws {
        let rig = await started()
        try cache("e", in: rig)
        rig.player.downloads.follow(online: false, metered: false)
        let before = rig.player.playback.generation
        rig.player.play(songs("a", "b", "c", "d", "e"))
        await rig.settle()
        #expect(rig.audio.played.map(\.item.cacheKey) == ["e-251"])
        #expect(rig.player.playback.generation == before + 2, "b, c and d never started")
        #expect(!rig.music.calls.contains { $0.hasPrefix("stream") || $0.hasPrefix("premium") })
    }

    @Test func offlineWithNothingKeptItStopsAndSaysSo() async {
        let rig = await started()
        rig.player.downloads.follow(online: false, metered: false)
        var toasts = rig.player.toasts.makeAsyncIterator()
        rig.player.play(songs("a", "b", "c"))
        await rig.settle()
        #expect(rig.audio.played.isEmpty && rig.player.current?.id == "a")
        #expect(!rig.player.isPlaying && !rig.player.isBuffering)
        #expect(await toasts.next() == "You're offline, and nothing else in the queue is downloaded.")
    }

    @Test func offlineAKeptCopyThatFailsEndsTheSkip() async throws {
        let rig = await started()
        try cache("b", in: rig)
        rig.player.downloads.follow(online: false, metered: false)
        rig.settings.value.repeatMode = .all
        rig.player.play(songs("a", "b", "c"))
        await rig.settle()
        #expect(rig.playing?.cacheKey == "b-251")
        let before = rig.player.playback.generation
        rig.player.handle(.failed(id: try #require(rig.playing).id, message: "Damaged.", fromCopy: true))
        await rig.settle()
        #expect(rig.audio.played.count == 1, "the copy dropped, nothing else kept")
        #expect(!rig.player.isPlaying && rig.player.current?.id == "b")
        #expect(rig.player.playback.generation == before + 1, "streamed once, then stopped")
    }
}
