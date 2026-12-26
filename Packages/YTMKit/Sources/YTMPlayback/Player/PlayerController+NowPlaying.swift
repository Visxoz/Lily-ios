import Foundation
import YTMCore

extension PlayerController {
    /// After signing in to Spotify or out, which changes what moving art a song has.
    public func refreshMotion() {
        guard let current, !isPlayingStorySoundtrack else { return }
        nowPlaying?.showMotion(of: current, animatedArt, fetching: !isStopped, again: true)
    }

    /// Tells the player when Now Playing is on screen so `.tall` motion clips download only while visible
    public func setNowPlayingVisible(_ visible: Bool) {
        guard nowPlayingVisible != visible else { return }
        nowPlayingVisible = visible
        let cancelled = nowPlaying?.setNowPlayingVisible(visible) == true
        guard visible || cancelled else { return }
        if let current, !isPlayingStorySoundtrack, animatedArt != .off, !isStopped {
            nowPlaying?.showMotion(of: current, animatedArt, fetching: playback.started || deferredStart == nil)
        }
    }

    /// Only a new song, not one shown again as on repeat or a retry, reloads its rating and lyrics.
    func present(_ track: Track, at position: Double, resolving: Bool = false, playing: Bool = true, cancelPrefetch: Bool = true) {
        let newSong = current?.id != track.id || (isJamSelection(track.id) && showingFileLyrics)
        let carried = newSong ? nil : deferredStart
        current = track
        presentations += 1
        forgetSegments()
        cancelAfterStart(keepingExtending: !newSong)
        // Shown now, the engine takes it as the item loads
        updateShowSpeed()
        if cancelPrefetch { cancelPrefetchNext() }
        // The autoplay radio goes with its seed until playback reaches it
        if let start = autoplayed?.entries?.lowerBound, let at = queue.currentIndex, queue.entries[at].id >= start {
            autoplayed = nil
        }
        if duration != playback.duration { duration = playback.duration }
        playback.heldPosition = position
        if isPlaying != playing { isPlaying = playing }
        let immediate = playback.started
        let story = isPlayingStorySoundtrack
        nowPlaying?.show(
            track, duration: duration, animatedArt: story ? .off : animatedArt, fetching: immediate, deferring: !immediate,
            maxArtworkEdge: story ? ImagePipeline.cardEdge : ImagePipeline.playerEdge
        )
        // Skip scheduling a session write while resolving so slow mobile data doesn't double-write
        if !resolving { persistSoon() }
        if newSong {
            exhaustedAutoplaySeed = nil
            // The engine drops it as the song loads
            clearLoopState()
            cancelPrefetchLyrics(except: track.id)
            cancelStaleAITagLookups()
            // Even in Low Data Mode, as the user asked for the block. Not a video, whose known AI song would skip it mid-start
            if !track.isVideo, !isJamSelection(track.id) { checkAITag(of: track) }
            if immediate {
                loadRating()
            } else {
                // Drop the old song's rating now, then fetch the new one once sound starts
                resetRating(to: track)
                owedRating = signedIn ? ratingGeneration : nil
            }
            cancelLyricsAndMarkers()
            forgetLyricsAndMarkers()
        }
        var deferLyrics = false
        if showsLyrics {
            if immediate {
                loadLyrics()
            } else if !showCachedLyrics(for: track) {
                if lyrics == .idle { lyrics = .loading }
                deferLyrics = true
            }
        }
        if !immediate {
            deferredStart = DeferredStart(
                generation: playback.generation, track: track, wantsLyrics: deferLyrics, radioSeed: carried?.radioSeed
            )
            armAfterStart(delay: resolving ? initialAfterStartDelay : afterStartDelay)
        }
    }

    func cancelLyricsAndMarkers() {
        lyricsLoad?.cancel()
        lyricsLoad = nil
        markersLoad?.cancel()
        markersLoad = nil
        deferredMarkers = nil
    }

    func forgetLyricsAndMarkers() {
        lyricsFor = nil
        if lyrics != .idle { lyrics = .idle }
        markersFor = nil
        if markers != nil { markers = nil }
        if markersError != nil { markersError = nil }
    }

    private var showingFileLyrics: Bool {
        if case .loaded(let lyrics) = lyrics { return lyrics.source == Lyrics.fromFile }
        return false
    }

    /// Shows lyrics already in memory or marks an episode unavailable without waiting on sound
    private func showCachedLyrics(for track: Track) -> Bool {
        let id = track.id
        if lyricsFor == id { return true }
        if track.isEpisode {
            lyricsFor = id
            lyrics = .unavailable
            return true
        }
        if !isolatesJamLyrics(id), let cached = lyricsCache.value(for: id), cached.picked == lyricsPicks[id].untimed {
            lyricsFor = id
            lyrics = cached.lyrics.map { loaded($0) } ?? .unavailable
            return true
        }
        return false
    }

    /// Longer wait while the stream resolves so slow cellular fetches aren't crowded
    var initialAfterStartDelay: Duration { afterStartDelay * 8 / 3 }

    func armAfterStart(delay: Duration? = nil) {
        guard let deferred = deferredStart, deferred.generation == playback.generation else { return }
        let generation = deferred.generation
        let wait = delay ?? afterStartDelay
        afterStart?.cancel()
        afterStart = Task { [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            guard let self, !Task.isCancelled, playback.generation == generation else { return }
            runAfterStart()
        }
    }

    func cancelAfterStart(keepingExtending: Bool = false) {
        afterStart?.cancel()
        afterStart = nil
        if !keepingExtending, deferredStart?.radioSeed != nil { playback.extending = false }
        deferredStart = nil
        if lyrics == .loading, lyricsFor == nil { lyrics = .idle }
    }

    /// Runs tap-time network work held back until first sound or its fallback, once per song start
    func runAfterStart() {
        afterStart?.cancel()
        afterStart = nil
        guard let deferred = deferredStart, deferred.generation == playback.generation else {
            cancelAfterStart()
            return
        }
        guard isPlaying, playback.reopen == nil else {
            // Keep deferred work for resume, though open lyrics shouldn't stay stuck loading while paused
            if !isPlaying, deferred.wantsLyrics {
                deferredStart?.wantsLyrics = false
                settleDeferredLyrics()
            }
            return
        }
        deferredStart = nil
        if let seed = deferred.radioSeed { queueRadio(of: seed, forAutoplay: false) }
        if let owed = owedRating {
            owedRating = nil
            // Unless a rating or a newer load has moved on since
            if ratingGeneration == owed { loadRating() }
        }
        if isPlayingStorySoundtrack {
            nowPlaying?.fetchArtwork(for: deferred.track, maxEdge: ImagePipeline.cardEdge)
        } else {
            nowPlaying?.fetchArtworkAndMotion(for: deferred.track, animatedArt: animatedArt)
        }
        if deferred.wantsLyrics { settleDeferredLyrics() }
    }

    /// Loads lyrics still open, those closed since stop showing as loading
    private func settleDeferredLyrics() {
        if showsLyrics {
            loadLyrics()
        } else if lyrics == .loading, lyricsFor == nil {
            lyrics = .idle
        }
    }

    /// Shows the stream's quality, and fills in a length the song lacked.
    func show(_ stream: ResolvedStream) {
        if self.stream != stream { self.stream = stream }
        if losslessWatch?.generation != playback.generation {
            losslessWatch?.timer?.cancel()
            losslessWatch = stream.isLossless ? LosslessWatch(generation: playback.generation) : nil
            losslessHealthy?.cancel()
            losslessHealthy = nil
        }
        watchLossless()
        playback.currentPremium = stream.isPremium
        if playback.duration <= 0, let length = stream.duration {
            playback.duration = length
            if duration != length { duration = length }
            nowPlaying?.setDuration(length)
        }
        showSegments()
    }

    /// Loads the playing song's lyrics, unless they are shown or loading.
    func loadLyrics() {
        guard let current else {
            if lyrics != .idle { lyrics = .idle }
            return
        }
        let id = current.id
        guard lyricsFor != id else { return }
        lyricsLoad?.cancel()
        lyricsLoad = nil
        guard !showCachedLyrics(for: current) else { return }
        lyricsFor = id
        let picked = lyricsPicks[id].untimed
        let isolated = isolatesJamLyrics(id)
        // A provisional answer stays up while asked again, `present` clears it for another song
        if case .loaded = lyrics {} else if lyrics != .loading { lyrics = .loading }
        var joined: PrefetchedLyrics?
        if let ahead = lyricsAhead.removeValue(forKey: id) {
            if !isolated, ahead.picked == picked {
                joined = ahead
            } else {
                ahead.task.cancel()
            }
        }
        let fetch: @Sendable () async -> Result<LyricsFetchOutcome, any Error>
        if let joined {
            let joinedTask = joined.task
            fetch = {
                await withTaskCancellationHandler {
                    await joinedTask.value
                } onCancel: {
                    joinedTask.cancel()
                }
            }
        } else {
            let planned = lyricsFetch(for: current).fetch
            fetch = { await Result { try await planned() } }
        }
        lyricsLoad = Task { [weak self] in
            let fetched = await fetch()
            guard let self else { return }
            // Once the state below settles: `prefetchSung` waited for these, or asks itself after a failure.
            defer { prefetchSung() }
            // Kept even when the song has changed meanwhile, for when it plays again.
            if !isolated, case .success(let found) = fetched {
                remember(
                    found.lyrics, for: id, picked: picked, provisional: found.provisional, cacheToDisk: found.cacheToDisk
                )
            }
            guard !Task.isCancelled, lyricsFor == id else { return }
            lyricsLoad = nil
            switch fetched {
            case .success(let found):
                lyrics = found.lyrics.map { self.loaded($0) } ?? .unavailable
                // Provisional or a picked source's none, which may be a failure, so asked again when shown
                if found.provisional || found.lyrics == nil && picked.source != nil { lyricsFor = nil }
            case .failure(let error):
                // Asked again when next shown.
                lyricsFor = nil
                if case .loaded = lyrics { return }
                lyrics = .failed(String(localized: "Couldn't load lyrics: \(sentence(for: error))"))
            }
        }
    }

    /// Cancels in-flight next-song lyrics prefetches, optionally sparing `id`
    func cancelPrefetchLyrics(except keepID: String? = nil) {
        for (id, ahead) in lyricsAhead where id != keepID {
            ahead.task.cancel()
            lyricsAhead[id] = nil
        }
    }

    /// Fetches the next song's lyrics ahead, only while lyrics are on screen: for a streamed video, its known
    /// song version's, which plays in its place.
    func prefetchLyrics(of track: Track) {
        guard showsLyrics, !isolatesJamLyrics(track.id) else { return }
        let song = localStream(track.id) == nil ? songVersion(for: track.id) ?? track : track
        let id = song.id
        let picked = lyricsPicks[id].untimed
        guard id != current?.id, lyricsCache.peek(id)?.picked != picked else { return }
        if let existing = lyricsAhead[id] {
            if existing.picked == picked { return }
            existing.task.cancel()
            lyricsAhead[id] = nil
        }
        let fetch = lyricsFetch(for: song).fetch
        lyricsAheadSerial += 1
        let token = lyricsAheadSerial
        let task = Task<Result<LyricsFetchOutcome, any Error>, Never> { [weak self] in
            // Not `try?`, which would fold a song without lyrics into a failure.
            let result = await Result { try await fetch() }
            guard let self else { return result }
            // Only populate when still owned as a prefetch, a joined `loadLyrics` handles its own result
            guard lyricsAhead[id]?.token == token else { return result }
            lyricsAhead[id] = nil
            if !Task.isCancelled, case .success(let found) = result {
                remember(
                    found.lyrics, for: id, picked: picked, provisional: found.provisional, cacheToDisk: found.cacheToDisk
                )
            }
            prefetchSung()
            return result
        }
        lyricsAhead[id] = PrefetchedLyrics(token: token, picked: picked, task: task)
    }

    func nextLyricsDiskGeneration() -> UInt64 {
        lyricsDiskGeneration += 1
        return lyricsDiskGeneration
    }

    /// A picked source's none isn't kept, as its fetch never throws so it may be a failure
    func remember(
        _ found: Lyrics?, for id: String, picked: LyricsPick, provisional: Bool = false, cacheToDisk: Bool = true
    ) {
        guard lyricsPicks[id].untimed == picked, found != nil || picked.source == nil, !provisional else { return }
        lyricsCache.set(CachedLyrics(lyrics: found, picked: picked), for: id)
        if cacheToDisk {
            let generation = nextLyricsDiskGeneration()
            let disk = lyricsDiskCache
            Task { await disk.save(found, for: id, picked: picked, generation: generation) }
        }
        downloads.keepLyrics(found, for: id)
    }

    /// Remembers a firm Premium answer across launches, so it isn't asked for again on the first songs.
    func syncPremiumStatus() {
        let status = chooser.status
        if premiumStatus != status { premiumStatus = status }
        let (known, none) = (status == .premium, status == .notPremium)
        guard known || none, settings.value.premiumAccount != known || settings.value.noPremium != none else { return }
        settings.value.premiumAccount = known
        settings.value.noPremium = none
    }
}
