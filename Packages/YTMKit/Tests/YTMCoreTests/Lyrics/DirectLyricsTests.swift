import Foundation
import Testing
@testable import YTMCore

@Suite(.timeLimit(.minutes(1))) struct DirectLyricsTests {
    private let song = Track(id: "a", title: "Tune", artists: [ArtistRef(id: "artist", name: "Band")], duration: 186)

    @Test func aPickerSharesTheWholeLookupAndIgnoresPlaylistEdits() async {
        let sites = DirectLyrics()
        let gate = CallGate()
        let lyrics = Lyrics(lines: ["First"], source: KuGou.source)
        let fetch: @Sendable (LyricsSource, Track) async -> DirectLyrics.Answer = { _, _ in
            await gate.enter()
            return .found(lyrics)
        }
        var inPlaylist = song
        inPlaylist.thumbnail = "new"
        inPlaylist.artists[0].id = nil
        inPlaylist.setVideoId = "entry"
        inPlaylist.historyToken = "history"
        inPlaylist.trackNumber = 5
        #expect(LyricsRecording(song) == LyricsRecording(inPlaylist))
        let first = Task { await sites.lyrics(.kugou, for: song, fetch: fetch) }
        await gate.waitUntilEntered()
        async let picker = sites.lyrics(.kugou, for: inPlaylist, fetch: fetch)
        await gate.open()
        let both = await [first.value, picker]
        #expect(both == [lyrics, lyrics])
        let cached = await sites.lyrics(.kugou, for: inPlaylist, fetch: fetch)
        #expect(cached == lyrics)
        #expect(await gate.runs == 1)
    }

    @Test func aDifferentSourceRecordingOrClientGetsItsOwnAnswer() async {
        let sites = DirectLyrics()
        let words = Lyrics(lines: ["Line"])
        let found = await sites.lyrics(.kugou, for: song) { _, _ in .found(words) }
        let otherSource = await sites.lyrics(.lrclib, for: song) { _, _ in .miss }
        let otherClient = await DirectLyrics().lyrics(.kugou, for: song) { _, _ in .miss }
        #expect(found == words)
        #expect(otherSource == nil)
        #expect(otherClient == nil)
        var versions = Array(repeating: song, count: 5)
        versions[0].duration = 187
        versions[1].title += " (Live)"
        versions[2].artists.append(ArtistRef(id: nil, name: "Guest"))
        versions[3].id = "b"
        versions[4].isVideo = true
        for other in versions {
            let answer = await sites.lyrics(.kugou, for: other) { _, _ in .miss }
            #expect(answer == nil)
        }
    }

    @Test func failuresAndHugeAnswersAreNeverKept() async {
        let sites = DirectLyrics()
        let large = String(repeating: "A", count: 150_000)
        let word = Lyrics.Word(text: large, start: 0, end: 2)
        for reply in [
            DirectLyrics.Answer.failed,
            .found(Lyrics(lines: [])),
            .found(Lyrics(lines: [large])),
            .found(Lyrics(lines: ["Line"], words: [[word]])),
        ] {
            let result = await sites.lyrics(.lrcRed, for: song) { _, _ in reply }
            let expected: Lyrics? = if case .found(let found) = reply { found } else { nil }
            #expect(result == expected)
        }
        let recovered = Lyrics(lines: ["Found"])
        let found = await sites.lyrics(.lrcRed, for: song) { _, _ in .found(recovered) }
        let kept = await sites.lyrics(.lrcRed, for: song) { _, _ in .failed }
        #expect(found == recovered)
        #expect(kept == recovered)
    }

    @Test func genuineMissesAreCachedWhileFailuresRetry() async {
        let sites = DirectLyrics()
        let missCalls = CallGate()
        await missCalls.open()
        let miss = await sites.lyrics(.lrclib, for: song) { _, _ in
            await missCalls.enter()
            return .miss
        }
        let cachedMiss = await sites.lyrics(.lrclib, for: song) { _, _ in
            await missCalls.enter()
            return .found(Lyrics(lines: ["Late"]))
        }
        #expect(miss == nil)
        #expect(cachedMiss == nil, "cached genuine miss skips a second fetch")
        #expect(await missCalls.runs == 1)

        let failCalls = CallGate()
        await failCalls.open()
        let failed = await sites.lyrics(.netease, for: song) { _, _ in
            await failCalls.enter()
            return .failed
        }
        let recovered = Lyrics(lines: ["Back online"])
        let retried = await sites.lyrics(.netease, for: song) { _, _ in
            await failCalls.enter()
            return .found(recovered)
        }
        #expect(failed == nil)
        #expect(retried == recovered, "transient failure is never cached")
        #expect(await failCalls.runs == 2)
    }

    @Test func aCancelledReaderCanTryAgainEvenWhenTheSiteIsSlowToStop() async {
        let sites = DirectLyrics()
        let gate = CallGate()
        let cancelled = Task {
            await sites.lyrics(.netease, for: song) { _, _ in
                await gate.enter()
                return .found(Lyrics(lines: ["Old"]))
            }
        }
        await gate.waitUntilEntered()
        cancelled.cancel()
        #expect(await cancelled.value == nil)
        let fresh = Lyrics(lines: ["New"])
        let retried = await sites.lyrics(.netease, for: song) { _, _ in .found(fresh) }
        #expect(retried == fresh)
        await gate.open()
        let kept = await sites.lyrics(.netease, for: song) { _, _ in .failed }
        #expect(kept == fresh)
    }

    @Test func netEaseStartsWithoutWaitingForTheHubAndRunsOnlyOnce() async {
        let (started, mark) = AsyncStream<Void>.makeStream()
        let calls = CallGate()
        await calls.open()
        let expected = Lyrics(lines: ["Line"], source: NetEase.source)
        let results = await LyricsSite.within(.seconds(5)) {
            await YTMusic.fetchSources(
                for: song, needed: [.betterLyrics, .netease],
                hub: { _, providers in
                    #expect(providers == ["golyrics"])
                    for await _ in started { break }
                    return LyricsHub.Found()
                },
                direct: { source, _ in
                    #expect(source == .netease)
                    await calls.enter()
                    mark.yield()
                    return expected
                },
                youtube: { nil }
            )
        }
        mark.finish()
        #expect(results == [.netease: expected])
        #expect(await calls.runs == 1)
    }

    @Test func thePickerUpgradesKuGouLinesOnceAndKeepsThemOnAMiss() async {
        let sites = DirectLyrics()
        let calls = CallGate()
        await calls.open()
        let lines = Lyrics(lines: ["First"], starts: [1], translations: ["Premier"], source: KuGou.source)
        let words = Lyrics(lines: ["First"], starts: [1], words: [[Lyrics.Word(text: "First", start: 1, end: 2)]], source: KuGou.source)
        func pick(_ existing: Lyrics, reply: DirectLyrics.Answer) async -> Lyrics? {
            let result = await YTMusic.fetchSources(
                for: song, needed: [.betterLyrics], existingKuGou: existing,
                hub: { _, providers in
                    #expect(providers == ["golyrics"])
                    return LyricsHub.Found()
                },
                direct: { source, track in
                    #expect(source == .kugou)
                    return await sites.lyrics(source, for: track) { _, _ in
                        await calls.enter()
                        return reply
                    }
                },
                youtube: { nil }
            )
            return result[.kugou]
        }
        let wordsKept = await pick(words, reply: .failed)
        #expect(wordsKept == words)
        #expect(await calls.runs == 0)
        let linesKept = await pick(lines, reply: .failed)
        let upgraded = await pick(lines, reply: .found(words))
        let upgradeKept = await pick(lines, reply: .failed)
        #expect(linesKept == lines)
        #expect(upgraded == words)
        #expect(upgradeKept == words)
        #expect(await calls.runs == 2)
    }

    @Test func dismissingThePickerStopsFallbackSearches() async {
        let gate = CallGate()
        let picker = Task {
            await YTMusic.fetchSources(
                for: song, needed: [.betterLyrics, .lrclib, .lrcRed],
                hub: { _, _ in
                    await gate.enter()
                    return nil
                },
                direct: { _, _ in
                    Issue.record("A fallback search started after dismissal")
                    return nil
                },
                youtube: { nil }
            )
        }
        await gate.waitUntilEntered()
        picker.cancel()
        await gate.open()
        #expect(await picker.value.isEmpty)
    }

    @Test func anImpossibleLengthNeverReachesKuGou() async throws {
        var invalid = song
        invalid.duration = Int.max
        #expect(try await KuGou.lyrics(for: invalid) == nil)
    }

    @Test func netEaseAntiBotResponseIsNotCachedAsAMiss() async {
        let sites = DirectLyrics()
        let calls = CallGate()
        await calls.open()
        let antiBot = Data(#"{"code":-460,"msg":"Cheating"}"#.utf8)
        let searchOK = Data(#"{"result":{"songs":[{"id":42,"name":"Tune","artists":[{"name":"Band"}],"duration":186000}]},"code":200}"#.utf8)
        let lyricOK = Data(#"{"lrc":{"lyric":"[00:01.00]Hello\n"},"code":200}"#.utf8)

        let fetch: @Sendable (LyricsSource, Track) async -> DirectLyrics.Answer = { _, track in
            let attempt = await calls.runs
            await calls.enter()
            let timed = await LyricsSite.withinResult(.seconds(4)) {
                try await NetEase.lyrics(for: track) { path, _ in
                    if attempt == 0 { return antiBot }
                    return path == "/api/search/get" ? searchOK : lyricOK
                }
            }
            return switch timed {
            case .answered(let lyrics?): .found(lyrics)
            case .answered(nil): .miss
            case .failed: .failed
            }
        }

        let blocked = await sites.lyrics(.netease, for: song, fetch: fetch)
        #expect(blocked == nil, "anti-bot reply fails cleanly")
        let recovered = await sites.lyrics(.netease, for: song, fetch: fetch)
        #expect(recovered?.lines == ["Hello"], "anti-bot -460 is never cached as a miss")
        #expect(await calls.runs == 2)
    }
}
