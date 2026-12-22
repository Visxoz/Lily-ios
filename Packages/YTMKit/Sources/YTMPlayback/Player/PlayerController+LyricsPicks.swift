import YTMCore

/// Outcome of a lyrics fetch, separating phone-cache hits from network fetches
struct LyricsFetchOutcome: Sendable {
    let lyrics: Lyrics?
    let provisional: Bool
    let cacheToDisk: Bool
}

extension PlayerController {
    /// The playing song's lyrics source and timing as set by hand
    public var lyricsPick: LyricsPick {
        current.map { lyricsPicks[$0.id] } ?? LyricsPick()
    }

    /// Each source's lyrics, only when choosing as it asks every site (a song's captions only if none has it), reusing what's loaded
    public func lyricsSources() async -> [LyricsSource: Lyrics] {
        guard let current, !current.isEpisode else { return [:] }
        let existing: Lyrics? = if case .loaded(let shown) = lyrics { shown } else { nil }
        return await music.lyricsSources(for: withKnownDuration(current), existing: existing)
    }

    /// Seconds the lyrics are moved by, the song's own timing plus every song's
    func lyricsOffset(of pick: LyricsPick) -> Double {
        Double(pick.tenths + settings.value.lyricsOffsetTenths) / 10
    }

    /// The playing song's lyrics offset in seconds
    public var lyricsOffset: Double { lyricsOffset(of: lyricsPick) }

    /// As the setting says, censored words filled in or not
    func loaded(_ found: Lyrics) -> LyricsState {
        .loaded(found.filling(settings.value.fillCensoredLyrics))
    }

    /// Shows and keeps `found` from `source`, nil for automatic, timing reset as sites' timings differ
    public func pickLyrics(_ source: LyricsSource?, found: Lyrics?, for id: String) {
        // The site already picked, a searched record's too, is left as it is
        guard lyricsPicks[id].source != source else { return }
        pick(source, record: nil, showing: found, for: id)
    }

    /// Shows and keeps a search result, fetched again by its record once no longer cached
    public func pickLyrics(_ result: LyricsSearch.Result, for id: String) {
        pick(result.source, record: result.record, showing: result.lyrics, for: id)
    }

    private func pick(_ source: LyricsSource?, record: String?, showing found: Lyrics?, for id: String) {
        guard current?.id == id else { return }
        var wrong = lyricsPicks[id].wrong
        // Picking a reported site by hand takes the report back
        if let source { wrong.remove(source) }
        repick(LyricsPick(source: source, wrong: wrong, record: record), showing: found, for: id)
    }

    /// Marks the showing lyrics' site wrong for the song, so Automatic moves on to the next
    public func reportWrongLyrics() {
        guard let id = current?.id, case .loaded(let shown) = lyrics, let site = LyricsSource(of: shown) else { return }
        repick(LyricsPick(wrong: lyricsPicks[id].wrong.union([site])), showing: nil, for: id)
    }

    /// Shows `found` from the pick's source, else fetches afresh
    private func repick(_ pick: LyricsPick, showing found: Lyrics?, for id: String) {
        lyricsPicks[id] = pick
        saveLyricsPicksSoon()
        // A downloaded song's old copy goes, `remember` overwrites the disk cache when `found` is in hand
        downloads.lyrics.remove([id])
        lyricsLoad?.cancel()
        lyricsLoad = nil
        lyricsAhead.removeValue(forKey: id)?.task.cancel()
        if pick.source != nil, let found {
            lyricsFor = id
            remember(found, for: id, picked: pick.untimed)
            lyrics = loaded(found)
        } else {
            let generation = nextLyricsDiskGeneration()
            let disk = lyricsDiskCache
            Task { await disk.remove(id, generation: generation) }
            lyricsCache.remove(id)
            lyricsFor = nil
            // The rejected lyrics go at once rather than stay up while asked again
            if lyrics != .loading { lyrics = .loading }
            loadLyrics()
        }
    }

    /// Positive `tenths` later, negative earlier, within five seconds
    public func setLyricsTiming(tenths: Int, for id: String) {
        guard current?.id == id else { return }
        let clamped = min(max(tenths, -LyricsPick.maxTenths), LyricsPick.maxTenths)
        guard lyricsPicks[id].tenths != clamped else { return }
        lyricsPicks[id].tenths = clamped
        saveLyricsPicksSoon()
    }

    func saveLyricsPicksSoon() {
        lyricsPicksSaving.schedule { [weak self] in self?.saveLyricsPicks() }
    }

    func saveLyricsPicks() {
        guard lyricsPicksLoaded else { return }
        lyricsPicksSaving.cancel()
        store.save(lyricsPicks, to: .lyrics)
    }

    /// Read again on return should the file have been locked at launch
    public func loadLyricsPicks() async {
        guard !lyricsPicksLoaded, let read = await Self.readLyricsPicks(store), !lyricsPicksLoaded else { return }
        // Keeps what was picked while locked, never yet written
        var merged = read
        merged.merge(lyricsPicks)
        lyricsPicks = merged
        lyricsPicksLoaded = true
        if merged != read { saveLyricsPicksSoon() }
    }

    /// Fills in a known stream or file duration when the track itself lacked one, saving a `/next` length lookup
    func withKnownDuration(_ song: Track) -> Track {
        guard song.duration == nil else { return song }
        let currentSeconds: Double? = song.id == current?.id ? (stream?.duration ?? (duration > 0 ? duration : nil)) : nil
        let seconds = currentSeconds
            ?? prefetcher.kept(song.id)?.stream.duration
            ?? downloads.index.songs[song.id]?.stream.duration
            ?? (isJamSelection(song.id) ? nil : downloads.files.files[song.id]?.seconds)
        guard let seconds, seconds > 0 else { return song }
        var known = song
        known.duration = Int(seconds.rounded())
        return known
    }

    /// Keep tagged lyrics and any Jam result for the same ID out of each other's cache
    func isolatesJamLyrics(_ id: String) -> Bool {
        isJamSelection(id) && (files.has(id) || lyricsCache.peek(id)?.lyrics?.source == Lyrics.fromFile)
    }

    /// Downloads are the user's own library work, independent of the playing queue
    func lyricsFetch(for song: Track, forDownload: Bool = false) -> (picked: LyricsPick, fetch: @Sendable () async throws -> LyricsFetchOutcome) {
        let song = withKnownDuration(song)
        let (music, picked, saved, disk) = (music, lyricsPicks[song.id].untimed, downloads.lyrics, lyricsDiskCache)
        let source = picked.source
        // A Jam suggestion mustn't read tags from a personal file with the same song ID
        let allowFile = forDownload || !isJamSelection(song.id)
        let file = allowFile && source == nil ? downloads.files.stream(for: song.id)?.url : nil
        return (picked, {
            if song.isEpisode {
                return LyricsFetchOutcome(lyrics: nil, provisional: false, cacheToDisk: false)
            }
            let own: Lyrics? = if let file { await YourFiles.lyrics(in: file) } else { nil }
            if own?.isSynced == true {
                return LyricsFetchOutcome(lyrics: own, provisional: false, cacheToDisk: false)
            }
            // Timed lyrics beat plain ones from your file
            func best(_ other: Lyrics?) -> Lyrics? { other?.isSynced == true || own == nil ? other : own }
            if let kept = await saved.read(song.id), allowFile || kept?.source != Lyrics.fromFile {
                return LyricsFetchOutcome(lyrics: best(kept), provisional: false, cacheToDisk: false)
            }
            if let cached = await disk.read(song.id, picked: picked), allowFile || cached?.source != Lyrics.fromFile {
                return LyricsFetchOutcome(lyrics: best(cached), provisional: false, cacheToDisk: false)
            }
            if let source {
                let found = if let record = picked.record {
                    await music.lyrics(record: record, from: source)
                } else {
                    await music.lyrics(for: song, from: [source])[source]
                }
                return LyricsFetchOutcome(lyrics: found, provisional: false, cacheToDisk: true)
            }
            let start = ContinuousClock.now
            let found: Lyrics?
            do {
                found = try await music.lyrics(for: song, excluding: picked.wrong)
            } catch where own != nil {
                // Tagged lyrics stand in, provisional so asked again
                return LyricsFetchOutcome(lyrics: own, provisional: true, cacheToDisk: false)
            }
            return LyricsFetchOutcome(
                lyrics: best(found), provisional: !song.isVideo && music.lyricsHeld(since: start), cacheToDisk: true
            )
        })
    }

    @concurrent
    static func readLyricsPicks(_ store: FileStore) async -> LyricsPicks? {
        store.loadUnlessLocked(LyricsPicks.self, from: .lyrics, or: LyricsPicks())
    }
}
