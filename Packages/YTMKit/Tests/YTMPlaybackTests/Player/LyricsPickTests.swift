import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct LyricsPickTests {
    private let own = Lyrics(lines: ["la"])
    private let kugou = Lyrics(lines: ["la"], starts: [1], source: "Source: KuGou")

    /// Started with `picks` saved and song a's lyrics showing
    private func showing(_ picks: LyricsPicks = LyricsPicks(), set: @Sendable (inout FakeMusic.State) -> Void = { _ in }) async -> Rig {
        let rig = Rig()
        rig.store.save(picks, to: .lyrics)
        await rig.player.start()
        rig.music.set { [own, kugou] in
            $0.lyrics["a"] = own
            $0.lyricsSources["a"] = [.youtube: own, .kugou: kugou]
        }
        rig.music.set(set)
        rig.player.showsLyrics = true
        rig.player.play(songs("a"))
        await rig.settle()
        await rig.player.lyricsLoad?.value
        return rig
    }

    private func asked(_ rig: Rig) -> [String] {
        rig.music.calls.filter { $0.hasPrefix("lyrics") || $0.hasPrefix("sources") }
    }

    @Test func anEpisodeAsksNoSiteForLyrics() async {
        let rig = await started()
        rig.music.set { [kugou] in $0.lyricsSources["e"] = [.kugou: kugou] }
        var episode = song("e")
        episode.episode = ""
        rig.player.showsLyrics = true
        rig.player.play([episode])
        await rig.settle()
        await rig.player.lyricsLoad?.value
        #expect(rig.player.lyrics == .unavailable)
        #expect(await rig.player.lyricsSources().isEmpty)
        #expect(asked(rig).isEmpty)
    }

    @Test func aPickedSourceIsAskedAloneUntilAutomaticIsPickedAgain() async {
        var picks = LyricsPicks()
        picks["a"] = LyricsPick(source: .kugou, tenths: 3)
        let rig = await showing(picks)
        #expect(rig.player.lyrics == .loaded(kugou))
        #expect(asked(rig) == ["sources a kugou"])
        rig.player.pickLyrics(nil, found: nil, for: "a")
        await rig.player.lyricsLoad?.value
        rig.player.persistSession()
        #expect(rig.player.lyrics == .loaded(own))
        #expect(rig.store.load(LyricsPicks.self, from: .lyrics)?["a"] == LyricsPick(), "the timing starts again with the source")
    }

    @Test func aPickedSourceWithoutLyricsHasNoneUntilAskedAgain() async {
        var picks = LyricsPicks()
        picks["a"] = LyricsPick(source: .lrclib)
        let rig = await showing(picks)
        #expect(rig.player.lyrics == .unavailable)
        #expect(asked(rig) == ["sources a lrclib"], "not the automatic choice's")
        #expect(rig.player.lyricsCache.peek("a") == nil, "perhaps a timeout, so not kept")
        rig.music.set { [kugou] in $0.lyricsSources["a"] = [.lrclib: kugou] }
        rig.player.showsLyrics = false
        rig.player.showsLyrics = true
        await rig.player.lyricsLoad?.value
        #expect(rig.player.lyrics == .loaded(kugou))
    }

    @Test func aPickedSourceFetchedAheadWithoutLyricsIsNotKept() async {
        var picks = LyricsPicks()
        picks["b"] = LyricsPick(source: .lrclib)
        let rig = await showing(picks)
        rig.player.prefetchLyrics(of: song("b"))
        await rig.yieldToTasks()
        #expect(asked(rig).contains("sources b lrclib"))
        #expect(rig.player.lyricsCache.peek("b") == nil)
    }

    @Test func aPickShowsAtOnceAndTimingStaysWithinFiveSeconds() async {
        let rig = await showing()
        #expect(asked(rig) == ["lyrics a"], "automatic, as nothing was picked")
        let found = await rig.player.lyricsSources()
        #expect(found == [.youtube: own, .kugou: kugou])
        rig.player.pickLyrics(.kugou, found: found[.kugou], for: "a")
        #expect(rig.player.lyrics == .loaded(kugou), "from the lyrics in hand")
        rig.player.setLyricsTiming(tenths: 80, for: "a")
        #expect(rig.player.lyricsPick.tenths == LyricsPick.maxTenths)
        rig.player.setLyricsTiming(tenths: -80, for: "a")
        rig.player.setLyricsTiming(tenths: 3, for: "b")
        #expect(rig.player.lyricsPick == LyricsPick(source: .kugou, tenths: -LyricsPick.maxTenths), "a song not playing is left")
        #expect(rig.player.lyricsPicksSaving.isPending, "rapid timing taps debounce instead of writing every tap")
        rig.player.persistSession()
        #expect(!rig.player.lyricsPicksSaving.isPending)
        #expect(rig.store.load(LyricsPicks.self, from: .lyrics)?["a"] == rig.player.lyricsPick)
    }

    @Test func aFetchFromAPickSinceChangedIsNotKept() async {
        let rig = await showing()
        rig.player.lyricsPicks["b"] = LyricsPick(source: .kugou)
        rig.player.remember(own, for: "b", picked: LyricsPick())
        #expect(rig.player.lyricsCache.peek("b") == nil)
        rig.player.lyricsPicks["b"] = LyricsPick(wrong: [.youtube])
        rig.player.remember(own, for: "b", picked: LyricsPick())
        #expect(rig.player.lyricsCache.peek("b") == nil, "a report since made counts as a change")
    }

    @Test func aReportSkipsTheSiteFromThenOnUntilPickedByHand() async {
        let rig = await showing()
        rig.music.set { [kugou] in $0.lyrics["a"] = kugou }
        rig.player.reportWrongLyrics()
        await rig.player.lyricsLoad?.value
        rig.player.persistSession()
        #expect(asked(rig) == ["lyrics a", "lyrics a without youtube"])
        #expect(rig.player.lyrics == .loaded(kugou))
        #expect(rig.store.load(LyricsPicks.self, from: .lyrics)?["a"] == LyricsPick(wrong: [.youtube]), "kept on the phone")
        rig.player.reportWrongLyrics()
        await rig.player.lyricsLoad?.value
        #expect(rig.player.lyricsPick.wrong == [.youtube, .kugou])
        rig.player.pickLyrics(.youtube, found: own, for: "a")
        #expect(rig.player.lyricsPick == LyricsPick(source: .youtube, wrong: [.kugou]), "picked by hand, so no longer wrong")
    }

    @Test func lyricsFoundWhileASiteIsOnHoldAreKeptOnlyFromAPickedSource() async {
        var picks = LyricsPicks()
        picks["b"] = LyricsPick(source: .kugou)
        let rig = await showing(picks) { [kugou] in
            $0.lyricsOnHold = true
            $0.lyricsSources["b"] = [.kugou: kugou]
        }
        #expect(rig.player.lyrics == .loaded(own), "shown all the same")
        #expect(rig.player.lyricsCache.peek("a") == nil, "only what the other sites had, so asked again")
        rig.player.showsLyrics = false
        rig.player.showsLyrics = true
        #expect(rig.player.lyrics == .loaded(own), "kept on screen while asked again")
        await rig.player.lyricsLoad?.value
        #expect(asked(rig) == ["lyrics a", "lyrics a"], "asked again when next shown")
        rig.player.prefetchLyrics(of: song("b"))
        await rig.yieldToTasks()
        #expect(rig.player.lyricsCache.peek("b")?.lyrics == kugou, "a picked source's answer is its own")
    }

    @Test func pickingCachedLyricsPreservesTheNewDiskCacheEntry() async {
        let rig = await showing()
        for _ in 0..<200 {
            if await rig.player.lyricsDiskCache.read("a", picked: LyricsPick()) != nil { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        rig.player.pickLyrics(.kugou, found: kugou, for: "a")
        rig.player.persistSession()
        for _ in 0..<200 {
            if await rig.player.lyricsDiskCache.read("a", picked: LyricsPick(source: .kugou)) == .some(kugou) { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        await rig.yieldToTasks()
        #expect(
            await rig.player.lyricsDiskCache.read("a", picked: LyricsPick(source: .kugou)) == .some(kugou),
            "newly picked lyrics stay on disk without a racing remove"
        )

        let relaunched = await started(Rig(store: rig.store))
        relaunched.player.showsLyrics = true
        await relaunched.play(songs("a"))
        await relaunched.player.lyricsLoad?.value
        #expect(relaunched.player.lyrics == .loaded(kugou))
        #expect(asked(relaunched).isEmpty, "relaunch reads the saved pick from disk with zero network calls")
    }

    @Test func aSearchedRecordShowsAtOnceAndIsAskedForByItsIDOnceUncached() async {
        let searched = Lyrics(lines: ["found"], starts: [2], source: "Source: LRCLIB")
        let rig = await showing()
        rig.player.pickLyrics(LyricsSearch.Result(source: .lrclib, record: "42", title: "A", artist: "B", duration: 200, lyrics: searched), for: "a")
        rig.player.persistSession()
        #expect(rig.player.lyrics == .loaded(searched), "from the result in hand")
        #expect(rig.store.load(LyricsPicks.self, from: .lyrics)?["a"] == LyricsPick(source: .lrclib, record: "42"))

        var picks = LyricsPicks()
        picks["a"] = LyricsPick(source: .lrclib, record: "42")
        let fresh = await showing(picks) { [searched] in $0.records["42"] = searched }
        #expect(fresh.player.lyrics == .loaded(searched))
        #expect(fresh.music.calls.contains("record lrclib 42"), "the record, not the site's own match")
        fresh.player.pickLyrics(.lrclib, found: nil, for: "a")
        #expect(fresh.player.lyricsPick == LyricsPick(source: .lrclib, record: "42"), "its site's pill keeps the record")
    }

    @Test func censoredWordsSwapBackAndForthWithTheSetting() async {
        let filled = Lyrics(lines: ["what the **** is this"]).uncensored(from: [Lyrics(lines: ["what the hell is this"])])
        #expect(filled.lines == ["what the hell is this"])
        let rig = await showing { [filled] in $0.lyrics["a"] = filled }
        #expect(rig.player.lyrics == .loaded(filled))
        rig.settings.value.fillCensoredLyrics = false
        rig.player.apply(rig.settings.value)
        #expect(rig.player.lyrics == .loaded(filled.filling(false)), "no fetch needed")
        #expect(filled.filling(false).lines == ["what the **** is this"])
        rig.settings.value.fillCensoredLyrics = true
        rig.player.apply(rig.settings.value)
        #expect(rig.player.lyrics == .loaded(filled))
    }

    @Test func theGlobalTimingAddsToTheSongsOwn() async {
        let rig = await showing()
        rig.player.setLyricsTiming(tenths: 3, for: "a")
        rig.settings.value.lyricsOffsetTenths = -10
        #expect(rig.player.lyricsOffset == -0.7)
    }

    @Test func aPickMadeWhileTheFileIsLockedJoinsItOnReturn() async throws {
        var picks = LyricsPicks()
        picks["b"] = LyricsPick(source: .lrclib)
        let (store, unlock) = try lockedStore(picks, in: .lyrics)
        let rig = await started(Rig(store: store))
        await rig.play(songs("a"))
        rig.player.setLyricsTiming(tenths: 3, for: "a")
        await rig.player.loadLyricsPicks()
        #expect(!rig.player.lyricsPicksLoaded, "still locked")
        try unlock()
        #expect(store.load(LyricsPicks.self, from: .lyrics) == picks, "nothing saved over it while locked")
        await rig.player.loadLyricsPicks()
        rig.player.persistSession()
        let saved = try #require(store.load(LyricsPicks.self, from: .lyrics))
        #expect(saved["a"] == LyricsPick(tenths: 3) && saved["b"] == LyricsPick(source: .lrclib))
        #expect(rig.player.lyricsPicks == saved)
    }
}
