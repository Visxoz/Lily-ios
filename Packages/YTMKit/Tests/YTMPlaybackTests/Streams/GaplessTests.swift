import Foundation
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

struct GaplessTests {
    private func track(_ album: String?, _ number: Int?) -> Track {
        Track(id: "x", title: "x", album: album.map { AlbumRef(id: $0, name: "Album") }, trackNumber: number)
    }

    @Test func runsAnAlbumOnWithoutFading() {
        let first = track("a", 1)
        #expect(GaplessScheduler.inAlbumOrder(first, track("a", 2)))
    }

    @Test func fadesBetweenAnythingElse() {
        let first = track("a", 1)
        #expect(!GaplessScheduler.inAlbumOrder(first, track("a", 5)), "shuffled")
        #expect(!GaplessScheduler.inAlbumOrder(first, track("a", nil)), "numbers unknown, so not known to be in order")
        #expect(!GaplessScheduler.inAlbumOrder(track("a", nil), track("a", nil)), "as two of an album met in a radio or playlist")
        #expect(GaplessScheduler.transition(.automix, from: song("a", album: "x"), to: song("b", album: "x")) == .automix)
        #expect(!GaplessScheduler.inAlbumOrder(first, track("b", 2)))
        #expect(!GaplessScheduler.inAlbumOrder(track(nil, nil), track(nil, nil)))
        #expect(!GaplessScheduler.inAlbumOrder(nil, first))
        #expect(!GaplessScheduler.inAlbumOrder(track("a", .max), track("a", 0)))
    }

    @Test func aCrossfadeLastsAsSetAtAnySpeed() {
        var settings = Settings()
        settings.crossfade = true
        settings.crossfadeSeconds = 6
        #expect(settings.transition() == .crossfade(6, .equalPower))
        #expect(settings.transition(at: 1.25) == .crossfade(7.5, .equalPower), "of the song, 6 seconds heard")
    }

    @Test func queuesEarlierByTheFadeAndTheSilenceItMayCut() {
        #expect(GaplessScheduler.lead(.gapless, speed: 1) == 15)
        #expect(GaplessScheduler.lead(.crossfade(6, .equalPower), speed: 1) == 25)
        #expect(GaplessScheduler.lead(.crossfade(12, .smooth), speed: 1) == 31, "the longest fade offered")
        #expect(GaplessScheduler.lead(.automix, speed: 1) == 89, "the outgoing window, its sound end and both songs' models")
        #expect(abs(GaplessScheduler.lead(.crossfade(6, .equalPower), speed: 1.2) - 28) < 1e-9, "only opening the next takes clock time")
    }

    @Test func queuesTheNextSongOnceNearTheEnd() {
        var scheduler = GaplessScheduler()
        let (a, b) = (song("a"), song("b"))
        func plan(at position: Double) -> (stale: Bool, due: (id: String, transition: Transition)?) {
            scheduler.plan(position: position, duration: 200, started: true, current: a, next: b, transition: .crossfade(6, .equalPower), speed: 1)
        }
        #expect(plan(at: 170).due == nil, "too early, even with a fade")
        #expect(plan(at: 176).due?.id == "b")
        #expect(plan(at: 176).due?.transition == .crossfade(6, .equalPower), "songs of different albums fade")
        scheduler.markTried("b")
        #expect(plan(at: 190).due == nil, "a failed attempt is not retried every tick")
    }

    @Test func retriesAFailedAttemptOnceAfterAShortWait() {
        var scheduler = GaplessScheduler()
        let (a, b) = (song("a"), song("b"))
        let failedAt = ContinuousClock.now
        func due(after wait: Duration) -> Bool {
            scheduler.plan(
                position: 190, duration: 200, started: true, current: a, next: b, transition: .gapless, speed: 1, now: failedAt + wait
            ).due != nil
        }
        scheduler.markTried("b")
        scheduler.failed("b", at: failedAt)
        #expect(!due(after: .seconds(1)), "not on the next tick")
        #expect(due(after: scheduler.retryAfter))
        scheduler.markTried("b")
        #expect(!due(after: .seconds(60)), "under way again")
        scheduler.failed("b", at: failedAt)
        #expect(!due(after: .seconds(60)), "only the once")
        scheduler.forget()
        scheduler.markTried("b")
        scheduler.failed("b", at: failedAt)
        #expect(due(after: scheduler.retryAfter), "afresh once it is next again")
    }

    @Test @MainActor func aNextSongWhoseStreamFailedOnceIsStillQueued() async {
        let rig = await started()
        rig.player.gapless.retryAfter = .zero
        rig.music.set { $0.failing = ["b"] }
        await rig.play(songs("a", "b"))
        await rig.tick(at: 186)
        #expect(rig.audio.next == nil, "its stream failed")
        rig.music.set { $0.failing = [] }
        await rig.tick(at: 187)
        #expect(rig.audio.next?.id.hasPrefix("b#") == true, "one blip no longer costs the transition")
    }

    @Test @MainActor func aGuessStillResolvingAtTheDeadlineIsTakenForMonochromeToBetter() async {
        let rig = await started()
        await rig.play(songs("a", "b"))
        await rig.tick(at: 100)
        rig.player.prefetcher.clear()
        _ = rig.player.prefetcher.begin("b", guess: true) { FakeMusic.stream("b") }
        let asked = rig.music.calls.filter { $0 == "stream b" }.count
        // Off again before anything awaits, so the player never applies it and Monochrome, shared by every test, stays off
        rig.settings.value.lossless = true
        rig.player.updateGapless(at: 186)
        rig.settings.value.lossless = false
        #expect(rig.player.prefetcher.isPending("b"))
        let leftAGuess = rig.player.prefetcher.takePendingGuess("b") != nil
        #expect(!leftAGuess, "asked for as the song up next now")
        await rig.settle()
        #expect(rig.audio.next?.id.hasPrefix("b#") == true)
        #expect(rig.music.calls.filter { $0 == "stream b" }.count == asked, "YouTube isn't asked twice")
    }

    @Test @MainActor func aChangeOfNextSongTellsTheEngineWhetherAutomixStillFollows() async {
        let rig = await started()
        rig.settings.value.automix = true
        rig.player.apply(rig.settings.value)
        await rig.play(songs("a", "b", "c", "d"))
        await rig.tick(at: 150)
        #expect(rig.audio.next?.id.hasPrefix("b#") == true && rig.audio.nextTransition == .automix)
        rig.player.removeFromQueue(atOffsets: [1])
        await rig.settle()
        #expect(rig.audio.next == nil && rig.audio.nextTransition == .automix, "so it keeps its analysis of the playing song's end")
        await rig.tick(at: 151)
        #expect(rig.audio.next?.id.hasPrefix("c#") == true && rig.audio.nextTransition == .automix)
        rig.player.setSleepTimer(.endOfSong)
        #expect(rig.audio.next == nil && rig.audio.nextTransition == .gapless, "nothing follows, so the analysis under way is dropped")
    }

    @Test @MainActor func theEngineHearsWhetherAutomixFollowsHoweverTheNextSongWasDropped() async throws {
        let rig = await started()
        rig.settings.value.automix = true
        rig.player.apply(rig.settings.value)
        await rig.play(songs("a", "b"))
        await rig.tick(at: 150)
        #expect(rig.audio.next?.id.hasPrefix("b#") == true && rig.audio.nextTransition == .automix)
        rig.settings.value.quality = .low
        rig.player.apply(rig.settings.value)
        #expect(rig.audio.next == nil && rig.audio.nextTransition == .automix, "the old quality's stream goes, the analysis stays")
        await rig.tick(at: 151)
        let queued = try #require(rig.player.gapless.queued)
        var lossless = queued.prefetched.stream
        lossless.itag = Monochrome.itag
        let prefetched = StreamPrefetcher.Prefetched(stream: lossless, resolvedAt: .now, epoch: queued.prefetched.epoch)
        rig.player.gapless.setQueued(.init(trackID: queued.trackID, itemID: queued.itemID, prefetched: prefetched))
        rig.player.dropLosslessAhead()
        #expect(rig.audio.next == nil && rig.audio.nextTransition == .automix, "a lossless stream let go as its host rests, the same")
        rig.settings.value.automix = false
        rig.player.apply(rig.settings.value)
        #expect(rig.audio.nextTransition == .gapless, "told with nothing queued too, or the song's end is read for no mix")
    }

    @Test func runsAnAlbumInOrderStraightOnWhateverIsSet() {
        let scheduler = GaplessScheduler()
        func plan(at position: Double) -> (stale: Bool, due: (id: String, transition: Transition)?) {
            scheduler.plan(
                position: position, duration: 200, started: true, current: song("1", album: "a", number: 1),
                next: song("2", album: "a", number: 2), transition: .automix, speed: 1
            )
        }
        #expect(plan(at: 184).due == nil, "queued by the gapless lead alone")
        #expect(plan(at: 186).due?.transition == .gapless)
    }

    @Test func loopsRepeatOneStraightOnUnderAutomix() {
        let a = song("a", album: "x", number: 3)
        #expect(GaplessScheduler.transition(.automix, from: a, to: a) == .gapless)
        let crossfade = Transition.crossfade(6, .smooth)
        #expect(GaplessScheduler.transition(crossfade, from: a, to: a) == crossfade, "a fade the user picked stays")
        #expect(GaplessScheduler.transition(.automix, from: a, to: song("b")) == .automix)
    }
}
