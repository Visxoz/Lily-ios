import Foundation
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct CachedStreamsTests {
    /// `ids` whole in the play cache, as the engine keeps them
    private func cache(_ ids: String..., in rig: Rig) throws {
        for id in ids { rig.audio.cached["\(id)-251"] = try JSONEncoder().encode(FakeMusic.stream(id)) }
    }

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

    @Test func theRecordKeepsOnlyWhatNamesTheFile() throws {
        var stream = FakeMusic.stream("a")
        stream.url = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?expire=1&ip=203.0.113.9&itag=251&clen=1000&lmt=1&sig=x"))
        stream.headers = ["User-Agent": "Lily"]
        let kept = try JSONDecoder().decode(ResolvedStream.self, from: try #require(PlayerController.record(of: stream)))
        #expect(kept.url.absoluteString == "https://rr1.googlevideo.com/videoplayback?itag=251&clen=1000&lmt=1")
        #expect(kept.headers.isEmpty && kept.itag == 251 && kept.loudnessDb == 3)
    }

    @Test func onlineTheCachedCopyStandsInOnlyWithoutAConnection() async throws {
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
}
