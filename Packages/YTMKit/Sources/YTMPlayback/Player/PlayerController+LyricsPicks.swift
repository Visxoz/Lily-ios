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
        lyricsLoad = nil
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
    func lyricsFetch(
        for song: Track, offline: Bool = false
    ) -> (picked: LyricsPick, fetch: @Sendable () async throws -> (lyrics: Lyrics?, provisional: Bool)) {
        let (music, picked, saved) = (music, lyricsPicks[song.id].untimed, downloads.lyrics)
        let source = picked.source
        // Automatic reads lyrics tagged in your file too
        let file = source == nil ? downloads.files.stream(for: song.id)?.url : nil
        return (picked, {
            if song.isEpisode { return (nil, false) }
            let own: Lyrics? = if let file { await YourFiles.lyrics(in: file) } else { nil }
            if own?.isSynced == true { return (own, false) }
            // Timed lyrics beat plain ones from your file
            func best(_ other: Lyrics?) -> Lyrics? { other?.isSynced == true || own == nil ? other : own }
            if let kept = await saved.read(song.id) { return (best(kept), false) }
            // Only what is on the phone, provisional so the network is asked later
            if offline { return (own, true) }
            if let source { return (await music.lyrics(for: song, from: [source])[source], false) }
            let start = ContinuousClock.now
            let found: Lyrics?
            do {
                found = try await music.lyrics(for: song, excluding: picked.wrong)
            } catch where own != nil {
                // Tagged lyrics stand in, provisional so asked again
                return (own, true)
            }
            // A video's lyrics are YouTube's alone
            return (best(found), !song.isVideo && music.lyricsHeld(since: start))
        })
    }

    @concurrent
    static func readLyricsPicks(_ store: FileStore) async -> LyricsPicks {
        store.load(LyricsPicks.self, from: .lyrics) ?? LyricsPicks()
    }
}
