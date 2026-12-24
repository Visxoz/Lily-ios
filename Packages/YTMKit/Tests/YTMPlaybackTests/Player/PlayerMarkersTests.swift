import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct PlayerMarkersTests {
    @Test func asksOncePerSongShownAndKeepsTheAnswer() async {
        let rig = await started()
        let found = Markers(replays: ReplayCurve(intensities: [0.2, 1], peak: 30), chapters: [Chapter(title: "Intro", start: 0), Chapter(title: "Talk", start: 49)])
        rig.music.set { $0.markers["a"] = found }
        rig.player.play(songs("a", "b"))
        await rig.settle()
        let asked = { rig.music.calls.filter { $0.hasPrefix("markers") } }
        #expect(asked().isEmpty, "not asked for until shown")

        rig.player.loadMarkers()
        rig.player.loadMarkers()
        await rig.player.markersLoad?.value
        #expect(rig.player.markers == found)

        rig.player.next()
        await rig.settle()
        #expect(rig.player.markers == nil, "dropped with its song")
        rig.player.loadMarkers()
        await rig.player.markersLoad?.value
        #expect(rig.player.markers == Markers(replays: nil, chapters: []), "b has none, told from not yet")

        rig.player.play(songs("a"))
        await rig.settle()
        rig.player.loadMarkers()
        #expect(rig.player.markers == found, "kept from before")
        #expect(asked() == ["markers a", "markers b"])
    }

    @Test func aFailureShowsUntilAskedAgain() async {
        let rig = await started()
        rig.music.set { $0.failing = ["markers a"] }
        rig.player.play(songs("a", "b"))
        await rig.settle()
        rig.player.loadMarkers()
        await rig.player.markersLoad?.value
        #expect(rig.player.markers == nil)
        #expect(rig.player.markersError != nil)

        rig.music.set { $0.failing = [] }
        rig.player.loadMarkers()
        #expect(rig.player.markersError == nil, "cleared as it's asked again")
        await rig.player.markersLoad?.value
        #expect(rig.player.markers == Markers(replays: nil, chapters: []))

        rig.music.set { $0.failing = ["markers b"] }
        rig.player.next()
        await rig.settle()
        rig.player.loadMarkers()
        await rig.player.markersLoad?.value
        #expect(rig.player.markersError != nil)
        rig.player.play(songs("a"))
        await rig.settle()
        #expect(rig.player.markersError == nil, "dropped with its song")
    }

    @Test func skipsUploadsLocalFilesAndLowDataModeAndPassesIncludeChapters() async {
        let rig = await started()
        rig.player.play([Track(id: "u", title: "Upload", isUpload: true)])
        await rig.settle()
        rig.player.loadMarkers()
        #expect(rig.player.markers == Markers(replays: nil, chapters: []))
        #expect(rig.music.calls.filter { $0.hasPrefix("markers") }.isEmpty)

        rig.player.files.files["f"] = YourFile(track: song("f"), bytes: 10, seconds: 100, added: .now)
        rig.player.play(songs("f"))
        await rig.settle()
        rig.player.loadMarkers()
        #expect(rig.player.markers == .empty && rig.player.markersLoad == nil)

        rig.player.downloads.follow(online: true, metered: false, constrained: true)
        rig.player.play(songs("s"))
        await rig.settle()
        rig.player.loadMarkers()
        #expect(rig.player.markersLoad == nil)
        #expect(rig.music.calls.filter { $0.hasPrefix("markers") }.isEmpty)

        rig.player.downloads.follow(online: true, metered: false, constrained: false)
        rig.player.loadMarkers()
        await rig.player.markersLoad?.value
        var episode = song("e")
        episode.episode = "May 1"
        rig.player.play([episode])
        await rig.settle()
        rig.player.loadMarkers()
        await rig.player.markersLoad?.value
        let calls = rig.music.state.withLock(\.markersCalls)
        #expect(calls.count == 2)
        #expect(calls[0].videoId == "s" && calls[0].includeChapters == false)
        #expect(calls[1].videoId == "e" && calls[1].includeChapters == true)
    }

    @Test func defersMarkersUntilSoundStartsAndCancelsDuringSettleDelay() async {
        let rig = await started()
        rig.player.markersDelay = .seconds(30)
        rig.player.play(songs("a", "b"))
        await rig.settle()
        rig.player.loadMarkers()
        #expect(rig.player.markersLoad == nil && rig.player.deferredMarkers == "a", "held until first sound")

        if let id = rig.playing?.id { rig.player.handle(.started(id: id)) }
        let load = rig.player.markersLoad
        rig.player.markersDelay = .zero
        rig.player.next()
        await rig.settle()
        #expect(load?.isCancelled == true, "cancelled on skip during settle delay")
        #expect(!rig.music.calls.contains("markers a"))

        rig.player.loadMarkers()
        await rig.soundStarts()
        await rig.player.markersLoad?.value
        #expect(rig.music.calls.contains("markers b"))
    }

    @Test func pausedEpisodeLoadsChaptersWithoutSoundAndLowDataModeRecoversWithoutInfiniteSkeleton() async {
        let rig = await started()
        rig.player.markersDelay = .milliseconds(80)
        let chapters = Markers(replays: nil, chapters: [Chapter(title: "Intro", start: 0), Chapter(title: "Main", start: 60)])
        rig.music.set { $0.markers["ep"] = chapters }
        var episode = song("ep")
        episode.episode = "May 1"

        // Restored / paused episode loads chapters immediately even before sound starts
        rig.player.current = episode
        rig.player.loadMarkers()
        await rig.player.markersLoad?.value
        #expect(rig.player.markers == chapters, "paused episode does not wait for sound start")

        let ldm = await started()
        ldm.player.markersDelay = .milliseconds(80)
        ldm.music.set { $0.markers["ep2"] = chapters }
        var episode2 = song("ep2")
        episode2.episode = "May 2"
        ldm.player.downloads.follow(online: true, metered: false, constrained: true)
        await ldm.yieldToTasks()
        ldm.player.current = episode2
        ldm.player.loadMarkers()
        #expect(ldm.player.markers == .empty, "non-nil empty prevents infinite skeleton in ChaptersPanel")
        #expect(ldm.player.deferredMarkers == "ep2")
        #expect(ldm.music.calls.filter { $0.hasPrefix("markers") }.isEmpty)

        ldm.player.downloads.follow(online: true, metered: false, constrained: false)
        await ldm.settle()
        await ldm.player.markersLoad?.value
        #expect(ldm.player.markers == chapters, "deferred markers load automatically once Low Data Mode turns off")
        #expect(ldm.player.deferredMarkers == nil)
    }

    @Test func retryingFailedMarkersLoadsImmediatelyEvenBeforeSoundStarts() async {
        let rig = await started()
        rig.music.set { $0.failing = ["markers a"] }
        rig.player.current = song("a")
        rig.player.loadMarkers()
        await rig.player.markersLoad?.value
        #expect(rig.player.markersError != nil)

        rig.player.markersDelay = .seconds(10)
        rig.music.set {
            $0.failing = []
            $0.markers["a"] = Markers(replays: ReplayCurve(intensities: [0.2, 1], peak: 40), chapters: [])
        }
        // Tapping Try again calls loadMarkers() with markersError != nil
        rig.player.loadMarkers()
        await rig.player.markersLoad?.value
        #expect(rig.player.markers?.replays?.peak == 40)
        #expect(rig.player.markersError == nil)
    }

    @Test func offlineGatesRatingsAndDefersMarkersUntilBackOnline() async {
        let rig = await started()
        let curve = Markers(replays: ReplayCurve(intensities: [0.3, 1], peak: 25), chapters: [])
        rig.music.set {
            $0.signedIn = true
            $0.markers["a"] = curve
            $0.ratings["a"] = .like
        }
        await rig.player.accountDidChange()
        rig.player.downloads.index.songs["a"] = downloaded(song("a"))
        rig.player.downloads.follow(online: false, metered: false)
        await rig.yieldToTasks()

        await rig.play(songs("a"))
        #expect(rig.player.playback.started)
        rig.player.loadMarkers()
        await rig.yieldToTasks()
        #expect(!rig.music.calls.contains("rating a"), "rating fetch gated while offline")
        #expect(!rig.music.calls.contains("markers a"), "markers fetch gated while offline")
        #expect(rig.player.markers == .empty && rig.player.deferredMarkers == "a")

        rig.player.downloads.follow(online: true, metered: false)
        await rig.settle()
        await rig.player.markersLoad?.value
        #expect(rig.player.markers == curve && rig.player.deferredMarkers == nil)
        #expect(rig.music.calls.contains("markers a"))
    }
}
