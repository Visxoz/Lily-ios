import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct PlayRecorderSkipTests {
    private func watchPing() throws -> WatchTime {
        WatchTime(url: try #require(URL(string: "https://s.youtube.com/api/stats/watchtime")), scheduled: [10, 20, 30], every: 40, login: nil)
    }

    @Test func skippingUnderOneSecondDropsFinalWatchtimePing() async throws {
        let rig = Rig()
        let watch = try watchPing()
        rig.music.set {
            $0.signedIn = true
            $0.watchTime = watch
        }
        await rig.player.start()
        await rig.play(songs("a", "b", "c"))
        rig.player.onTick()
        rig.audio.currentTime = 0.5
        rig.player.onTick()
        // Moving straight on after 0.5 s drops the sub-second final ping
        rig.player.next()
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.music.calls.filter { $0.hasPrefix("watchtime") }.isEmpty)

        // Listening for at least 1 s before moving on still sends the final watchtime ping
        rig.player.onTick()
        for position in [0.4, 0.8, 1.2] {
            rig.audio.currentTime = position
            rig.player.onTick()
        }
        rig.player.next()
        await rig.settle()
        await rig.soundStarts()
        let sent = try #require(rig.music.calls.last { $0.hasPrefix("watchtime") })
        #expect(sent.contains("final=1") && sent.contains("st=0.000&et=1.200"))
    }

    @Test func finalSubSecondTailStillFlushesAfterPriorPeriodicPing() async throws {
        let rig = Rig()
        let watch = WatchTime(
            url: try #require(URL(string: "https://s.youtube.com/api/stats/watchtime")),
            scheduled: [0, 30], every: 40, login: nil
        )
        rig.music.set {
            $0.signedIn = true
            $0.watchTime = watch
        }
        await rig.player.start()
        rig.player.downloads.setOnScreen(true)
        await rig.play(songs("a", "b"))
        #expect(rig.player.historyPlays == 1)
        rig.player.onTick()
        rig.audio.currentTime = 0.5
        // First periodic ping flushes at scheduled 0 s, marking watch.hasSent
        rig.player.onTick()
        await rig.settle()
        let periodic = rig.music.calls.filter { $0.hasPrefix("watchtime") }
        #expect(periodic.count == 1)
        let first = try #require(periodic.first)
        #expect(!first.contains("final=1"))

        // A sub-second tail before moving on must still send the final=1 ping
        rig.audio.currentTime = 0.9
        rig.player.onTick()
        rig.player.next()
        await rig.settle()
        await rig.soundStarts()
        let all = rig.music.calls.filter { $0.hasPrefix("watchtime") }
        #expect(all.count == 2)
        let finalPing = try #require(all.last)
        #expect(finalPing.contains("final=1") && finalPing.contains("st=0.500&et=0.900"))
        #expect(rig.player.historyPlays == 2)

        // Restarting a song past 3 s via Previous bumps historyPlays without changing presentations
        let presentationsBefore = rig.player.presentations
        rig.audio.currentTime = 5.0
        rig.player.previous()
        #expect(rig.player.presentations == presentationsBefore)
        #expect(rig.player.historyPlays == 3)
    }

    @Test func nowPlayingCenterCapsArtworkEdgeInLowDataMode() async {
        let rig = await started()
        let center = NowPlayingCenter(
            player: rig.player, motionLoader: MotionArtwork.shared, supportedShapes: [], publishToSystem: false
        )
        #expect(center.preferredArtworkEdge() == ImagePipeline.playerEdge)

        rig.player.downloads.follow(online: true, metered: false, constrained: true)
        #expect(center.preferredArtworkEdge() == ImagePipeline.cardEdge)
        #expect(center.preferredArtworkEdge(requested: ImagePipeline.smallEdge) == ImagePipeline.smallEdge)

        rig.player.downloads.follow(online: true, metered: false, constrained: false)
        #expect(center.preferredArtworkEdge() == ImagePipeline.playerEdge)
    }

    @Test func nowPlayingCenterRepublishesDurationWhenResolvedWhilePaused() async throws {
        let rig = await started()
        let center = NowPlayingCenter(
            player: rig.player, motionLoader: MotionArtwork.shared, supportedShapes: [], publishToSystem: false
        )
        let untimed = Track(id: "u", title: "Untimed", artists: [ArtistRef(id: "UCu", name: "Artist")], duration: nil)
        center.show(untimed, duration: 0, animatedArt: .off, fetching: false)
        center.setPlayback(playing: false, advancing: false, elapsed: 0)
        let before = center.publishCount
        center.setDuration(185)
        try await waitFor { center.publishCount > before }
        #expect(center.publishCount == before + 1)
    }

    @Test func deferredRatingRunsWhenConnectionReturns() async throws {
        let rig = Rig()
        rig.music.set {
            $0.signedIn = true
            $0.ratings["a"] = .like
        }
        _ = await started(rig)
        rig.player.downloads.index.songs["a"] = DownloadedSong(track: song("a"), stream: FakeMusic.stream("a"), added: .now)
        rig.player.downloads.follow(online: false, metered: false)
        await rig.yieldToTasks()

        await rig.play(songs("a"))
        #expect(rig.player.rating == .none)
        #expect(!rig.music.calls.contains("rating a"), "skipped while offline")

        rig.player.downloads.follow(online: true, metered: false)
        try await waitFor { rig.player.rating == .like }
        #expect(rig.music.calls.contains("rating a"))
    }
}
