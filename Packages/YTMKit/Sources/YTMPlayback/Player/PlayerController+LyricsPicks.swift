import YTMCore

/// Outcome of a lyrics fetch, separating phone-cache hits from network fetches and word-sync checks
struct LyricsFetchOutcome: Sendable {
    let lyrics: Lyrics?
    let provisional: Bool
    let cacheToDisk: Bool
    let wordsChecked: Bool
}

extension PlayerController {
    /// The playing song's lyrics source and timing as set by hand
    public var lyricsPick: LyricsPick {
        current.map { lyricsPicks[$0.id] } ?? LyricsPick()
    }

    /// Every source's lyrics, only when choosing as it asks every site, reusing what is already loaded
    public func lyricsSources() async -> [LyricsSource: Lyrics] {
        guard let current, !current.isEpisode else { return [:] }
        let existing: Lyrics? = if case .loaded(let shown) = lyrics, lyricsFor == current.id { shown } else { nil }
        return await music.lyricsSources(for: withKnownDuration(current), existing: existing)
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
        // A downloaded song's old copy goes, `remember` overwrites the disk cache when `found` is in hand
        downloads.lyrics.remove([id])
        lyricsLoad?.cancel()
        lyricsLoad = nil
        lyricsAhead.removeValue(forKey: id)?.task.cancel()
        if pick.source != nil, let found {
            lyricsFor = id
            lyricsWordsChecked = true
            remember(found, for: id, picked: pick.untimed)
            lyrics = .loaded(found)
        } else {
            let generation = nextLyricsDiskGeneration()
            let disk = lyricsDiskCache
            Task { await disk.remove(id, generation: generation) }
            lyricsCache.remove(id)
            lyricsFor = nil
            lyricsWordsChecked = false
            loadLyrics()
        }
    }

    /// Positive `tenths` later, negative earlier, within five seconds
    public func setLyricsTiming(tenths: Int, for id: String) {
        guard current?.id == id else { return }
        lyricsPicks[id].tenths = min(max(tenths, -LyricsPick.maxTenths), LyricsPick.maxTenths)
        store.save(lyricsPicks, to: .lyrics)
    }

    /// Fills in a known stream or file duration when the track itself lacked one, saving a `/next` length lookup
    func withKnownDuration(_ song: Track) -> Track {
        guard song.duration == nil else { return song }
        let currentSeconds: Double? = song.id == current?.id ? (stream?.duration ?? (duration > 0 ? duration : nil)) : nil
        let seconds = currentSeconds
            ?? prefetcher.kept(song.id)?.stream.duration
            ?? downloads.index.songs[song.id]?.stream.duration
            ?? downloads.files.files[song.id]?.seconds
        guard let seconds, seconds > 0 else { return song }
        var known = song
        known.duration = Int(seconds.rounded())
        return known
    }

    /// `song`'s pick fetched, a download's copy and disk cache first, `provisional` if a held site may change it
    func lyricsFetch(
        for song: Track, offline: Bool = false, wordsPreferred: Bool = true
    ) -> (picked: LyricsPick, fetch: @Sendable () async throws -> LyricsFetchOutcome) {
        let song = withKnownDuration(song)
        let (music, picked, saved, disk) = (music, lyricsPicks[song.id].untimed, downloads.lyrics, lyricsDiskCache)
        let source = picked.source
        // Automatic reads lyrics tagged in your file too
        let file = source == nil ? downloads.files.stream(for: song.id)?.url : nil
        return (picked, {
            if song.isEpisode {
                return LyricsFetchOutcome(lyrics: nil, provisional: false, cacheToDisk: false, wordsChecked: true)
            }
            let own: Lyrics? = if let file { await YourFiles.lyrics(in: file) } else { nil }
            if own?.isSynced == true {
                return LyricsFetchOutcome(lyrics: own, provisional: false, cacheToDisk: false, wordsChecked: true)
            }
            // Timed lyrics beat plain ones from your file
            func best(_ other: Lyrics?) -> Lyrics? { other?.isSynced == true || own == nil ? other : own }
            if let kept = await saved.read(song.id) {
                return LyricsFetchOutcome(lyrics: best(kept), provisional: false, cacheToDisk: false, wordsChecked: true)
            }
            if let entry = await disk.readEntry(song.id, picked: picked, wordsPreferred: wordsPreferred) {
                let chosen = best(entry.lyrics)
                return LyricsFetchOutcome(
                    lyrics: chosen, provisional: false, cacheToDisk: false,
                    wordsChecked: entry.wordsChecked || chosen?.isWordSynced == true
                )
            }
            // Only what is on the phone, provisional so the network is asked later
            if offline {
                return LyricsFetchOutcome(lyrics: own, provisional: true, cacheToDisk: false, wordsChecked: false)
            }
            if let source {
                let found = await music.lyrics(for: song, from: [source])[source]
                return LyricsFetchOutcome(lyrics: found, provisional: false, cacheToDisk: true, wordsChecked: true)
            }
            let start = ContinuousClock.now
            let found: Lyrics?
            do {
                found = try await music.lyrics(for: song, excluding: picked.wrong, wordsPreferred: wordsPreferred)
            } catch where own != nil {
                // Tagged lyrics stand in, provisional so asked again
                return LyricsFetchOutcome(lyrics: own, provisional: true, cacheToDisk: false, wordsChecked: false)
            }
            let chosen = best(found)
            // A video's lyrics are YouTube's alone, so word-sync sites never apply
            let checked = wordsPreferred || song.isVideo || chosen?.isWordSynced == true
            return LyricsFetchOutcome(
                lyrics: chosen, provisional: !song.isVideo && music.lyricsHeld(since: start),
                cacheToDisk: true, wordsChecked: checked
            )
        })
    }

    @concurrent
    static func readLyricsPicks(_ store: FileStore) async -> LyricsPicks {
        store.load(LyricsPicks.self, from: .lyrics) ?? LyricsPicks()
    }
}
