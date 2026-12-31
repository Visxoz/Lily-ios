import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

private func episode(_ id: String, show: String? = "PLshow") -> Track {
    Track(id: id, title: "Episode \(id)", artists: [ArtistRef(id: nil, name: "Show")], duration: 3600, episode: "", showId: show)
}

/// Its episodes file unreadable as a locked one is, until `unlock`
private func lockedStore() throws -> (FileStore, unlock: () throws -> Void) {
    var memory = EpisodeMemory()
    memory.leave(episode("e"), at: 600, length: 3600)
    memory.setSpeed(1.3, forShow: "PLshow")
    memory.setSpeed(1.2, forShow: "PLother")
    return try lockedStore(memory, in: .episodes)
}

@MainActor
struct EpisodeMemoryTests {
    @Test func dropsAPlaceTooFarToSeekTo() throws {
        let file = #"{"positions":[{"id":"far","value":1e20},{"id":"e","value":600}],"speeds":[]}"#
        let memory = try JSONDecoder().decode(EpisodeMemory.self, from: Data(file.utf8))
        #expect(memory.position(of: episode("far")) == nil && memory.position(of: episode("e")) == 600)
    }

    @Test func keepsAPlaceAwayFromEitherEnd() {
        var memory = EpisodeMemory()
        let kept = episode("e")
        memory.leave(kept, at: 600, length: 3600)
        #expect(memory.position(of: kept) == 600)
        memory.leave(kept, at: 9, length: 3600)
        #expect(memory.position(of: kept) == nil, "barely begun, it starts over")
        memory.leave(kept, at: 3571, length: 3600)
        #expect(memory.position(of: kept) == nil, "all but finished, it starts over")
        memory.leave(kept, at: 3569, length: 3600)
        #expect(memory.position(of: kept) == 3569)
        memory.leave(kept, at: 4000, length: 3600)
        #expect(memory.position(of: kept) == nil && memory.isListened(kept), "run on past its end, as a Cast guess can")
        memory.leave(kept, at: 5000, length: 0)
        #expect(memory.position(of: kept) == 5000, "a length unknown ends nothing")
    }

    @Test func neverKeepsASong() {
        var memory = EpisodeMemory()
        memory.leave(song("a"), at: 100, length: 200)
        #expect(memory == EpisodeMemory())
    }

    @Test func longTracksKeepTheirPlaceButAreNeverMarkedListened() {
        #expect(!EpisodeMemory.keeps(song("a", seconds: 1199), length: 0))
        #expect(EpisodeMemory.keeps(song("a", seconds: 1200), length: 0))
        #expect(EpisodeMemory.keeps(song("a", seconds: 0), length: 1500), "the player's length")
        #expect(!EpisodeMemory.keeps(song("a", seconds: 0), length: 0))

        var memory = EpisodeMemory()
        let mix = song("mix", seconds: 3600)
        memory.leave(mix, at: 900, length: 3600)
        #expect(memory.position(of: mix) == 900)
        memory.leave(mix, at: 3590, length: 3600)
        #expect(memory.position(of: mix) == nil, "all but over")
        #expect(memory.listened.isEmpty, "only episodes are")
    }

    @Test func aShortTrailerIsNotMarkedListenedOnItsFirstTick() {
        var memory = EpisodeMemory()
        let trailer = Track(id: "t", title: "Trailer", duration: 20, episode: "", showId: "PLshow")
        memory.leave(trailer, at: 0.5, length: 20)
        #expect(!memory.isListened(trailer) && memory.position(of: trailer) == nil)
        memory.leave(trailer, at: 15, length: 20)
        #expect(!memory.isListened(trailer) && memory.position(of: trailer) == 15)
        memory.leave(trailer, at: 20, length: 20)
        #expect(memory.isListened(trailer) && memory.position(of: trailer) == nil, "heard to its end, it starts over")
        let short = Track(id: "s", title: "Short", duration: 35, episode: "", showId: "PLshow")
        memory.leave(short, at: 6, length: 35)
        #expect(!memory.isListened(short), "past the end's margin but barely begun")
    }

    @Test func aLongTrackPicksUpWhereItWasLeft() async throws {
        let mix = song("mix", seconds: 3600)
        let rig = await started().play([mix])
        await rig.tick(at: 900)
        await rig.play(songs("a"))
        await rig.play([mix])
        #expect(try #require(rig.audio.played.last).from == 900)
        #expect(!rig.player.isListened(mix) && !rig.player.hasPlace(mix), "Podcasts lists only episodes")
    }

    @Test func aLongTrackWithAPlaceIsNeverQueuedGapless() async throws {
        let mix = song("mix", seconds: 3600)
        let rig = await started().play([mix])
        await rig.tick(at: 900)
        await rig.play([song("a"), mix])
        rig.player.prefetcher.remove(mix.id)
        await rig.tick(at: 190)
        #expect(rig.audio.next == nil, "loaded afresh, so it picks up its place")
        #expect(rig.player.prefetcher.has(mix.id), "resolved ahead all the same")
        rig.player.handle(.finished)
        await rig.settle()
        #expect(try #require(rig.audio.played.last).from == 900)
    }

    @Test func castingAnEpisodeCarriesOnFromItsPlace() async {
        let rig = await started().play(songs("a"))
        rig.player.episodes.leave(episode("e"), at: 600, length: 3600)
        rig.cast(at: 10)
        rig.player.play([episode("e")])
        #expect(rig.player.currentTime == 600)
        rig.player.keepEpisodePosition()
        #expect(rig.player.episodes.position(of: episode("e")) == 600)
    }

    @Test func aGaplessEndForgetsALongTracksPlace() async throws {
        let mix = song("mix", seconds: 3600)
        let rig = await started().play([mix, song("a")])
        await rig.tick(at: 900)
        rig.player.setPaused(true)
        rig.player.setPaused(false)
        #expect(rig.player.episodes.position(of: mix) == 900)
        await rig.tick(at: 3590)
        let next = try #require(rig.audio.next, "a song after it still runs straight on")
        rig.player.handle(.advanced(id: next.id))
        await rig.settle()
        #expect(rig.player.current?.id == "a")
        #expect(rig.player.episodes.position(of: mix) == nil, "its end reached gapless")
    }

    @Test func replaysSoundtrackEndingGaplessKeepsTheUsersPlace() async throws {
        let mix = song("mix", seconds: 3600)
        let rig = await started().play([mix])
        await rig.tick(at: 900)
        await rig.play(songs("b"))
        #expect(rig.player.episodes.position(of: mix) == 900)

        #expect(rig.player.beginStorySoundtrack([mix, song("a")]))
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.player.isPlayingStorySoundtrack && rig.player.current?.id == "mix")
        await rig.tick(at: 3590)
        let next = try #require(rig.audio.next)
        rig.player.handle(.advanced(id: next.id))
        await rig.settle()
        #expect(rig.player.current?.id == "a")
        #expect(rig.player.episodes.position(of: mix) == 900)
    }

    @Test func keepsOnlyTheNewest() {
        var memory = EpisodeMemory()
        for n in 0...EpisodeMemory.positionLimit { memory.leave(episode("e\(n)"), at: 60, length: 3600) }
        #expect(memory.position(of: episode("e0")) == nil, "the oldest gone")
        #expect(memory.position(of: episode("e1")) == 60)
        for n in 0...EpisodeMemory.speedLimit { memory.setSpeed(1.2, forShow: "PL\(n)") }
        #expect(memory.speed(of: episode("x", show: "PL0")) == nil)
        #expect(memory.speed(of: episode("x", show: "PL1")) == 1.2)
        for n in 0...EpisodeMemory.listenedLimit { memory.setListened("e\(n)", true) }
        #expect(!memory.isListened(episode("e0")) && memory.isListened(episode("e1")))
    }

    @Test func marksListenedAtTheEndOrByHand() {
        var memory = EpisodeMemory()
        let kept = episode("e")
        memory.leave(kept, at: 900, length: 1800)
        #expect(memory.part(of: kept) == 0.5, "the length played over the row's")
        memory.leave(kept, at: 1790, length: 1800)
        #expect(memory.isListened(kept) && memory.position(of: kept) == nil)
        memory.leave(kept, at: 600, length: 1800)
        #expect(memory.isListened(kept) && memory.position(of: kept) == 600, "heard again it keeps the mark")
        memory.setListened(kept.id, false)
        #expect(!memory.isListened(kept) && memory.position(of: kept) == nil, "and starts over")
        memory.setListened(kept.id, true)
        #expect(memory.isListened(kept))
    }

    @Test func readsAFileFromBeforeListenedMarks() throws {
        let older = #"{"positions":[{"id":"e","value":600}],"speeds":[{"id":"PLshow","value":1.3}]}"#
        let memory = try JSONDecoder().decode(EpisodeMemory.self, from: Data(older.utf8))
        #expect(memory.position(of: episode("e")) == 600 && memory.speed(of: episode("x")) == 1.3)
        #expect(!memory.isListened(episode("e")) && memory.part(of: episode("e")) == 600.0 / 3600, "the row's length stands in")
    }

    @Test func anEpisodePicksUpWhereItWasLeftAcrossLaunches() async throws {
        let first = await started().play([episode("e")])
        await first.tick(at: 600)
        await first.play(songs("a"))
        first.player.persistSession()

        let second = await started(Rig(store: first.store))
        await second.play([episode("e")])
        #expect(try #require(second.audio.played.last).from == 600)
    }

    @Test func aFileLockedAtLaunchIsReadOnReturn() async throws {
        let (store, unlock) = try lockedStore()
        let rig = await started(Rig(store: store))
        await rig.player.loadEpisodes()
        #expect(!rig.player.episodesLoaded, "still locked")
        try unlock()
        await rig.player.loadEpisodes()
        await rig.play([episode("e")])
        #expect(try #require(rig.audio.played.last).from == 600)
        #expect(rig.audio.speed == 1.3)
    }

    @Test func whatPlaysWhileLockedOutlastsTheLateRead() async throws {
        let (store, unlock) = try lockedStore()
        let rig = await started(Rig(store: store))
        await rig.play([episode("s")])
        rig.player.setShowSpeed(0.9)
        await rig.tick(at: 300)
        await rig.play([episode("t")])
        try unlock()
        await rig.player.loadEpisodes()
        #expect(rig.audio.speed == 0.9, "the show's speed this session stands")
        rig.player.persistSession()

        let saved = try #require(store.load(EpisodeMemory.self, from: .episodes))
        #expect(saved.position(of: episode("s")) == 300)
        #expect(saved.position(of: episode("e")) == 600, "the file's own kept")
        #expect(saved.speed(of: episode("t")) == 0.9)
        #expect(saved.speed(of: episode("x", show: "PLother")) == 1.2)
    }

    @Test func aPauseKeepsItsPlaceOverAnOlderSession() async throws {
        let first = await started().play([episode("e")])
        await first.tick(at: 120)
        first.player.persistSession()
        await first.tick(at: 600)
        first.player.setPaused(true)

        let second = await started(Rig(store: first.store))
        #expect(second.player.currentTime == 600, "the session says 120")
        second.player.togglePlayPause()
        await second.settle()
        #expect(try #require(second.audio.played.last).from == 600)
    }

    @Test func aPlaceSoughtBeforeItLoadsIsKeptForAnotherQueue() async throws {
        let first = await started().play([episode("e")])
        await first.tick(at: 600)
        first.player.persistSession()

        let second = await started(Rig(store: first.store))
        second.player.seek(to: 1200)
        await second.play(songs("a"))
        #expect(second.player.episodes.position(of: episode("e")) == 1200)
        await second.play([episode("e")])
        #expect(try #require(second.audio.played.last).from == 1200)
    }

    @Test func aStopKeepsItsPlace() async throws {
        let rig = await started().play([episode("e")])
        await rig.tick(at: 600)
        rig.player.stop()
        await rig.play(songs("a"))
        await rig.play([episode("e")])
        #expect(try #require(rig.audio.played.last).from == 600)
    }

    @Test func noEpisodeIsQueuedGaplessEitherWay() async {
        for (tracks, near) in [([episode("e"), song("a")], 3590.0), ([song("a"), episode("e")], 190)] {
            let rig = await started().play(tracks)
            let next = tracks[1].id
            // As if resolved over an hour ago, at the start of a long episode
            rig.player.prefetcher.remove(next)
            await rig.tick(at: near)
            #expect(rig.audio.next == nil, "loaded afresh, so it picks up its place and speed")
            #expect(rig.player.prefetcher.has(next), "resolved ahead all the same")
        }
    }

    @Test func aNaturalEndForgetsThePlace() async throws {
        let rig = await started().play([episode("e")])
        await rig.tick(at: 600)
        rig.player.setPaused(true)
        rig.player.setPaused(false)
        #expect(rig.player.episodes.position(of: episode("e")) == 600)
        rig.audio.currentTime = 3595
        rig.player.handle(.finished)
        await rig.settle()
        #expect(rig.store.load(EpisodeMemory.self, from: .episodes)?.position(of: episode("e")) == nil)
        #expect(rig.store.load(EpisodeMemory.self, from: .episodes)?.isListened(episode("e")) == true)
        await rig.play([episode("e")])
        #expect(try #require(rig.audio.played.last).from == 0)
    }

    @Test func repeatOneStartsAnEpisodeOver() async throws {
        let rig = await started()
        rig.settings.value.repeatMode = .one
        rig.player.apply(rig.settings.value)
        await rig.play([episode("e")])
        await rig.tick(at: 600)
        rig.player.setPaused(true)
        rig.player.setPaused(false)
        await rig.tick(at: 3595)
        rig.player.handle(.finished)
        await rig.settle()
        #expect(rig.audio.played.count == 2)
        #expect(try #require(rig.audio.played.last).from == 0)
    }

    @Test func anItemTakesItsSpeedOnlyAsItLoads() async {
        let rig = await started().play([episode("e")])
        rig.player.setShowSpeed(1.3)
        await rig.play(songs("a"))
        rig.music.set { $0.held = ["f"] }
        rig.player.play([episode("f")])
        await rig.yieldToTasks()
        #expect(rig.audio.speed == 1 && rig.player.playbackSpeed == 1, "the output runs on unchanged while the stream resolves")
        rig.music.release("f")
        await rig.settle()
        #expect(rig.audio.speed == 1.3 && rig.player.playbackSpeed == 1.3)
    }

    @Test func aRestoredEpisodeTakesItsShowsSpeed() async {
        let first = await started().play([episode("e")])
        first.player.setShowSpeed(1.3)
        first.player.persistSession()

        let second = await started(Rig(store: first.store))
        #expect(second.audio.speed == 1.3)
    }

    @Test func onScreenAPauseWaitsForTheSession() async {
        let rig = await started().play([episode("e")])
        rig.player.downloads.setOnScreen(true)
        await rig.tick(at: 600)
        rig.player.setPaused(true)
        #expect(rig.store.load(EpisodeMemory.self, from: .episodes) == nil, "iOS lets an app on screen run on")
        rig.player.persistSession()
        #expect(rig.store.load(EpisodeMemory.self, from: .episodes)?.position(of: episode("e")) == 600)
    }

    @Test func keepsThePlaceEachMinuteOfAnEpisode() async {
        let rig = await started().play([episode("e")])
        rig.tick(through: 1...59)
        #expect(rig.store.load(EpisodeMemory.self, from: .episodes) == nil)
        rig.tick(through: 60...119)
        #expect(rig.store.load(EpisodeMemory.self, from: .episodes)?.position(of: episode("e")) == 60, "once a minute")
        rig.tick(through: 120...120)
        #expect(rig.store.load(EpisodeMemory.self, from: .episodes)?.position(of: episode("e")) == 120)

        let songRig = await started().play(songs("a"))
        songRig.tick(through: 1...120)
        #expect(songRig.store.load(EpisodeMemory.self, from: .episodes) == nil, "a song costs nothing")
    }

    @Test func anEpisodeAllButFinishedStartsOver() async throws {
        let rig = await started().play([episode("e")])
        await rig.tick(at: 3580)
        await rig.play(songs("a"))
        await rig.play([episode("e")])
        #expect(try #require(rig.audio.played.last).from == 0)
    }

    @Test func anEpisodePlaysAtItsShowsSpeed() async {
        let rig = await started()
        rig.settings.value.speed = 1.1
        rig.player.apply(rig.settings.value)
        await rig.play(songs("a"))
        rig.player.setShowSpeed(1.3)
        #expect(rig.audio.speed == 1.1, "a song has no show")
        await rig.play([episode("e")])
        #expect(rig.audio.speed == 1.1, "Settings' until the show has its own")
        rig.player.setShowSpeed(1.3)
        #expect(rig.audio.speed == 1.3)
        #expect(rig.settings.value.speed == 1.1, "the songs' speed stays")
        await rig.play(songs("b"))
        #expect(rig.audio.speed == 1.1)
        await rig.play([episode("f")])
        #expect(rig.audio.speed == 1.3, "every episode of the show")
        await rig.play([episode("g", show: "PLother")])
        #expect(rig.audio.speed == 1.1)
    }

    @Test func anEpisodeAlwaysKeepsItsPitch() async {
        let rig = await started()
        rig.settings.value.speedPreset = .slowed
        rig.player.apply(rig.settings.value)
        await rig.play(songs("a"))
        #expect(!rig.audio.keepsPitch && rig.audio.speed == 0.8)
        await rig.play([episode("e")])
        #expect(rig.audio.keepsPitch && rig.audio.speed == 0.8)
        await rig.play(songs("b"))
        #expect(!rig.audio.keepsPitch)
        rig.settings.value.keepsPitch = true
        rig.player.apply(rig.settings.value)
        #expect(rig.audio.keepsPitch, "heard at once")
    }

    @Test func aShowCanFollowSettingsAgain() async {
        let rig = await started()
        rig.settings.value.speed = 1.1
        rig.player.apply(rig.settings.value)
        await rig.play([episode("e")])
        rig.player.setShowSpeed(1.3)
        #expect(rig.player.showSpeed == 1.3)
        rig.player.setShowSpeed(nil)
        #expect(rig.player.showSpeed == nil && rig.audio.speed == 1.1)
        await rig.play([episode("f")])
        #expect(rig.audio.speed == 1.1, "for every episode of the show")
    }
}
