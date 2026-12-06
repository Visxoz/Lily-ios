import YTMCore

extension PlayerController {
    /// The playing song's lyrics source and timing as set by hand
    public var lyricsPick: LyricsPick {
        current.map { lyricsPicks[$0.id] } ?? LyricsPick()
    }

    /// Every source's lyrics, only when choosing as it asks every site
    public func lyricsSources() async -> [LyricsSource: Lyrics] {
        guard let current, !current.isEpisode else { return [:] }
        return await music.lyrics(for: current, from: Set(LyricsSource.allCases))
    }

    /// Shows and keeps `found` from `source`, nil for automatic, timing reset as sites' timings differ
    public func pickLyrics(_ source: LyricsSource?, found: Lyrics?, for id: String) {
        guard current?.id == id, lyricsPicks[id].source != source else { return }
        var wrong = lyricsPicks[id].wrong
        // Picking a reported site by hand takes the report back
        if let source { wrong.remove(source) }
        repick(LyricsPick(source: source, wrong: wrong), showing: found, for: id)
    }

    /// Marks the showing lyrics' site wrong for the song, so Automatic moves on to the next
    public func reportWrongLyrics() {
        guard let id = current?.id, case .loaded(let shown) = lyrics, let site = LyricsSource(of: shown) else { return }
        repick(LyricsPick(wrong: lyricsPicks[id].wrong.union([site])), showing: nil, for: id)
    }

    /// Shows `found` from the pick's source, else fetches afresh
    private func repick(_ pick: LyricsPick, showing found: Lyrics?, for id: String) {
        lyricsPicks[id] = pick
        store.save(lyricsPicks, to: .lyrics)
        // A downloaded song's old copy goes, `remember` saves the new pick's
        downloads.lyrics.remove([id])
        lyricsLoad?.cancel()
        if pick.source != nil, let found {
            lyricsFor = id
            remember(found, for: id, picked: pick)
            lyrics = .loaded(found)
        } else {
            lyricsCache.removeValue(forKey: id)
            lyricsFor = nil
            loadLyrics()
        }
    }

    /// Positive `tenths` later, negative earlier, within five seconds
    public func setLyricsTiming(tenths: Int, for id: String) {
        guard current?.id == id else { return }
        lyricsPicks[id].tenths = min(max(tenths, -LyricsPick.maxTenths), LyricsPick.maxTenths)
        store.save(lyricsPicks, to: .lyrics)
    }

    /// `song`'s pick fetched, a download's copy first, `provisional` if a held site may change it
    func lyricsFetch(for song: Track) -> (picked: LyricsSource?, fetch: @Sendable () async throws -> (lyrics: Lyrics?, provisional: Bool)) {
        let (music, source, saved) = (music, lyricsPicks[song.id].source, downloads.lyrics)
        return (source, {
            if song.isEpisode { return (nil, false) }
            if let kept = await saved.read(song.id) { return (kept, false) }
            if let source { return (await music.lyrics(for: song, from: [source])[source], false) }
            let start = ContinuousClock.now
            let found = try await music.lyrics(for: song)
            // A video's lyrics are YouTube's alone
            return (found, !song.isVideo && music.lyricsHeld(since: start))
        })
    }

    @concurrent
    static func readLyricsPicks(_ store: FileStore) async -> LyricsPicks {
        store.load(LyricsPicks.self, from: .lyrics) ?? LyricsPicks()
    }
}
