import YTMCore

extension PlayerController {
    /// The playing song's lyrics source and timing as set by hand
    public var lyricsPick: LyricsPick {
        current.map { lyricsPicks[$0.id] } ?? LyricsPick()
    }

    /// Every source's lyrics for the playing song, asked only when choosing as it asks every site
    public func lyricsSources() async -> [LyricsSource: Lyrics] {
        guard let current, !current.isEpisode else { return [:] }
        return await music.lyrics(for: current, from: Set(LyricsSource.allCases))
    }

    /// Shows and keeps `found` from `source`, or the automatic lyrics with no source, unless the song has changed or
    /// the pick is the same, resetting the timing as one site's is no guide to another's
    public func pickLyrics(_ source: LyricsSource?, found: Lyrics?, for id: String) {
        guard current?.id == id, lyricsPicks[id].source != source else { return }
        lyricsPicks[id] = LyricsPick(source: source)
        store.save(lyricsPicks, to: .lyrics)
        // A downloaded song's saved copy goes, the new pick's is saved as it's remembered
        downloads.lyrics.remove([id])
        lyricsLoad?.cancel()
        if source != nil, let found {
            lyricsFor = id
            remember(found, for: id, picked: source)
            lyrics = .loaded(found)
        } else {
            lyricsCache.removeValue(forKey: id)
            lyricsFor = nil
            loadLyrics()
        }
    }

    /// Moves the song `id`'s timed lyrics `tenths` of a second later, earlier below zero, within five seconds
    public func setLyricsTiming(tenths: Int, for id: String) {
        guard current?.id == id else { return }
        lyricsPicks[id].tenths = min(max(tenths, -LyricsPick.maxTenths), LyricsPick.maxTenths)
        store.save(lyricsPicks, to: .lyrics)
    }

    /// The source picked for `song`, nil for automatic, and a fetch from it alone trying a downloaded song's saved copy
    /// first, the answer `provisional` if a lyrics site on hold meanwhile could have changed it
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
