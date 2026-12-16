import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct DownloadedLyricsTests {
    private let own = Lyrics(lines: ["la"])
    private let kugou = Lyrics(lines: ["la"], starts: [1], source: "Source: KuGou")

    /// Started with songs `ids` downloaded
    private func holding(_ ids: String...) async -> Rig {
        let rig = await started()
        rig.player.downloads.index.singles = ids.map { song($0) }
        rig.player.downloads.index.songs = Dictionary(uniqueKeysWithValues: ids.map {
            ($0, DownloadedSong(track: song($0), stream: FakeMusic.stream($0), added: .now))
        })
        rig.player.downloads.setOnScreen(true)
        return rig
    }

    /// Waits for each song's fetch in turn, to the last
    private func fetched(_ downloads: YTMPlayback.Downloads) async {
        while let pass = downloads.lyrics.loading { await pass.value }
    }

    private func asked(_ rig: Rig) -> [String] {
        rig.music.calls.filter { $0.hasPrefix("lyrics") || $0.hasPrefix("sources") }
    }

    @Test func aBatchOfCacheHitsIncludesMissesAndFilesWithoutFetchingTwice() async {
        let rig = await holding("a", "b", "c")
        let downloads = rig.player.downloads
        for id in ["b", "file"] {
            downloads.files.files[id] = YourFile(track: song(id), bytes: 10, seconds: 100, added: .now)
        }
        for id in ["a", "b", "c", "file"] {
            rig.player.lyricsCache.set(CachedLyrics(lyrics: id == "b" ? nil : own, picked: LyricsPick()), for: id)
        }
        downloads.lyrics.failed = ["b", "file"]
        downloads.fetchLyrics()
        #expect(downloads.lyrics.loading == nil)
        #expect(downloads.lyrics.asked == ["a", "b", "c", "file"])
        #expect(downloads.lyrics.saved == downloads.lyrics.asked)
        #expect(await downloads.lyrics.read("b") == .some(nil))
        #expect(await downloads.lyrics.read("file") == .some(own))
        #expect(asked(rig).isEmpty)
    }

    @Test func aChangedPickFetchesBeforeRetryingEvenACachedFailure() async {
        let rig = await holding("retry", "fresh")
        let downloads = rig.player.downloads
        downloads.lyrics.failed.insert("retry")
        for id in ["fresh", "retry"] {
            rig.player.lyricsCache.set(CachedLyrics(lyrics: own, picked: LyricsPick()), for: id)
        }
        rig.player.lyricsPicks["fresh"] = LyricsPick(source: .kugou)
        rig.music.set { [kugou] in $0.lyricsSources["fresh"] = [.kugou: kugou] }
        downloads.fetchLyrics()
        #expect(downloads.lyrics.loading != nil)
        #expect(downloads.lyrics.saved.isEmpty)
        await fetched(downloads)
        #expect(asked(rig) == ["sources fresh kugou"])
        #expect(await downloads.lyrics.read("fresh") == .some(kugou))
        #expect(await downloads.lyrics.read("retry") == .some(own))
    }

    @Test func eachSongsLyricsAreFetchedOnceAndPlayFromThePhone() async {
        let rig = await holding("a", "b")
        let downloads = rig.player.downloads
        rig.music.set { [own] in $0.lyrics["a"] = own }
        downloads.resume()
        await fetched(downloads)
        let (a, b) = (await downloads.lyrics.read("a"), await downloads.lyrics.read("b"))
        #expect(a == .some(own))
        #expect(b == .some(nil), "remembered as having none")
        downloads.resume()
        await fetched(downloads)
        #expect(asked(rig).sorted() == ["lyrics a", "lyrics b"], "not asked again")

        rig.music.set { [kugou] in $0.lyrics["a"] = kugou }
        rig.player.showsLyrics = true
        rig.player.play(songs("a"))
        await rig.settle()
        await rig.player.lyricsLoad?.value
        #expect(rig.player.lyrics == .loaded(own), "from the phone, online too")
        #expect(asked(rig).count { $0 == "lyrics a" } == 1)
    }

    @Test func aFailedFetchWaitsForResumeAndGoesWithTheSong() async {
        let rig = await holding("a")
        let downloads = rig.player.downloads
        rig.music.set { $0.lyricsFail = true }
        downloads.reconcile()
        await fetched(downloads)
        downloads.reconcile()
        await fetched(downloads)
        #expect(asked(rig) == ["lyrics a"], "not again until downloads resume")

        rig.music.set { [own] in
            $0.lyricsFail = false
            $0.lyrics["a"] = own
        }
        downloads.resume()
        await fetched(downloads)
        #expect(asked(rig) == ["lyrics a", "lyrics a"])
        #expect(downloads.lyrics.saved == ["a"])

        downloads.remove(song("a"))
        #expect(downloads.lyrics.saved.isEmpty)
        await downloads.lyrics.load(keeping: ["a"])
        #expect(downloads.lyrics.saved.isEmpty, "its file is gone too")
    }

    @Test func aPickedSourceWithoutLyricsIsAskedOncePerLaunch() async {
        let rig = await holding("a")
        let downloads = rig.player.downloads
        rig.player.lyricsPicks["a"] = LyricsPick(source: .lrclib)
        downloads.resume()
        await fetched(downloads)
        downloads.resume()
        await fetched(downloads)
        #expect(asked(rig) == ["sources a lrclib"])
        #expect(downloads.lyrics.saved.isEmpty, "perhaps a timeout, so not kept")
    }

    @Test func aFileGoneIsSavedAgain() async {
        let rig = await holding("a")
        let downloads = rig.player.downloads
        downloads.resume()
        await fetched(downloads)
        let none = await downloads.lyrics.read("a")
        #expect(none == .some(nil), "written, as reads wait for the writes queued")
        try? FileManager.default.removeItem(at: rig.store.downloads.appending(path: "Lyrics/a"))
        let gone = await downloads.lyrics.read("a")
        #expect(gone == nil)
        downloads.reconcile()
        await fetched(downloads)
        let again = await downloads.lyrics.read("a")
        #expect(again == .some(nil))
        #expect(asked(rig) == ["lyrics a", "lyrics a"])
    }

    @Test func aHoldOnALyricsSiteStopsThePassWithoutAsking() async {
        let rig = await holding("a")
        let downloads = rig.player.downloads
        rig.music.set { $0.lyricsOnHold = true }
        downloads.resume()
        await fetched(downloads)
        #expect(asked(rig).isEmpty)
        rig.music.set { $0.lyricsOnHold = false }
        downloads.resume()
        await fetched(downloads)
        #expect(asked(rig) == ["lyrics a"])
    }

    @Test func theSavedCopyFollowsTheSongsPick() async {
        let rig = await holding("a")
        let downloads = rig.player.downloads
        rig.music.set { [own] in $0.lyrics["a"] = own }
        rig.player.showsLyrics = true
        rig.player.play(songs("a"))
        await rig.settle()
        await rig.player.lyricsLoad?.value
        let played = await downloads.lyrics.read("a")
        #expect(played == .some(own), "saved as the player fetched them")

        rig.player.pickLyrics(.kugou, found: kugou, for: "a")
        let picked = await downloads.lyrics.read("a")
        #expect(picked == .some(kugou))

        rig.player.pickLyrics(nil, found: nil, for: "a")
        await rig.player.lyricsLoad?.value
        let automatic = await downloads.lyrics.read("a")
        #expect(automatic == .some(own))
    }
}
