import Foundation
import os
import YTMCore

extension PlayerController {
    /// Rates `track` (nil for the one playing), or takes the rating back if the playing song already had it.
    /// Disliking the playing song skips it. Signed in only.
    public func rate(_ rating: Rating, track: Track? = nil) {
        guard let track = track ?? current else { return }
        let id = track.id
        let playing = id == current?.id
        let before = playing ? self.rating : .none
        let rating = rating == before ? .none : rating
        if playing {
            ratingGeneration += 1
            self.rating = rating
            if rating == .dislike { skip(past: id) }
        }
        let music = music
        Task { [weak self] in
            let result = await Result { try await music.rate(videoId: id, rating) }
            guard let self else { return }
            switch result {
            case .success:
                libraryRevision += 1
                downloads.rated(track, rating)
                let message = switch (rating, before) {
                case (.like, _): String(localized: "Added to your liked songs")
                case (.dislike, _): String(localized: "Disliked")
                case (.none, .dislike): String(localized: "Dislike removed")
                case (.none, .none): String(localized: "Rating removed")
                case (.none, .like): String(localized: "Removed from your liked songs")
                }
                say(message)
            case .failure(let error):
                // Undone on the player, unless it has moved on.
                if current?.id == id, self.rating == rating { self.rating = before }
                say(String(localized: "Couldn't rate the song: \(sentence(for: error))"))
            }
        }
    }

    /// After signing in to Spotify or out, which changes what moving art a song has.
    public func refreshMotion() {
        guard let current else { return }
        nowPlaying?.showMotion(of: current, animatedArt, fetching: !isStopped, again: true)
    }

    /// Tells the player when Now Playing is on screen so `.tall` motion clips download only while visible
    public func setNowPlayingVisible(_ visible: Bool) {
        guard nowPlayingVisible != visible else { return }
        nowPlayingVisible = visible
        let cancelled = nowPlaying?.setNowPlayingVisible(visible) == true
        guard visible || cancelled else { return }
        if let current, animatedArt != .off, !isStopped {
            nowPlaying?.showMotion(of: current, animatedArt, fetching: playback.started || deferredStart == nil)
        }
    }

    /// Only a new song, not one shown again as on repeat or a retry, reloads its rating and lyrics.
    func present(_ track: Track, at position: Double, resolving: Bool = false) {
        let newSong = current?.id != track.id
        let carried = newSong ? nil : deferredStart
        current = track
        presentations += 1
        forgetSegments()
        cancelAfterStart(keepingExtending: !newSong)
        // Shown now, the engine takes it as the item loads
        updateShowSpeed()
        cancelPrefetchNext()
        // The autoplay radio goes with its seed until playback reaches it
        if let start = autoplayed?.entries?.lowerBound, let at = queue.currentIndex, queue.entries[at].id >= start {
            autoplayed = nil
        }
        duration = playback.duration
        playback.heldPosition = position
        isPlaying = true
        let immediate = playback.started
        nowPlaying?.show(track, duration: duration, animatedArt: animatedArt, fetching: immediate, deferring: !immediate)
        persistSoon()
        var deferredRating: UInt64? = signedIn && carried?.rating == ratingGeneration ? carried?.rating : nil
        if newSong {
            exhaustedAutoplaySeed = nil
            cancelPrefetchLyrics(except: track.id)
            if immediate {
                loadRating(of: track.id)
            } else {
                // Clear the old song's rating now, then fetch the new one once sound starts
                ratingGeneration += 1
                if rating != .none { rating = .none }
                ratingLoad?.cancel()
                deferredRating = signedIn ? ratingGeneration : nil
            }
            lyricsLoad?.cancel()
            lyricsLoad = nil
            lyricsFor = nil
            lyricsWordsChecked = false
            lyrics = .idle
            markersLoad?.cancel()
            markersLoad = nil
            deferredMarkers = nil
            markersFor = nil
            markers = nil
            markersError = nil
        }
        var deferLyrics = false
        if showsLyrics || feedsLyrics {
            if immediate {
                loadLyrics()
            } else if !showCachedLyrics(for: track) {
                if showsLyrics, lyrics == .idle { lyrics = .loading }
                deferLyrics = true
            }
        }
        if !immediate {
            deferredStart = DeferredStart(
                generation: playback.generation, track: track, rating: deferredRating,
                wantsLyrics: deferLyrics, radioSeed: carried?.radioSeed
            )
            armAfterStart(delay: resolving ? initialAfterStartDelay : afterStartDelay)
        }
    }

    /// Shows lyrics already in memory or marks an episode unavailable without waiting on sound
    private func showCachedLyrics(for track: Track) -> Bool {
        let id = track.id
        let picked = lyricsPicks[id].untimed
        if lyricsFor == id {
            let alreadyWordSynced: Bool = if case .loaded(let shown) = lyrics { shown.isWordSynced } else { false }
            let needsUpgrade = showsLyrics && !lyricsWordsChecked && !alreadyWordSynced && !track.isEpisode && picked.source == nil
            if !needsUpgrade { return true }
        }
        if track.isEpisode {
            lyricsFor = id
            lyricsWordsChecked = true
            lyrics = .unavailable
            return true
        }
        if let cached = lyricsCache.value(for: id), cached.picked == picked {
            if cached.needsWordUpgrade(wordsPreferred: showsLyrics) {
                if let shown = cached.lyrics { lyrics = .loaded(shown) }
                return false
            }
            lyricsFor = id
            lyricsWordsChecked = cached.wordsChecked
            lyrics = cached.lyrics.map(LyricsState.loaded) ?? .unavailable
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
                if showsLyrics {
                    deferredStart?.wantsLyrics = false
                    loadLyrics()
                } else if !feedsLyrics, lyrics == .loading, lyricsFor == nil {
                    deferredStart?.wantsLyrics = false
                    lyrics = .idle
                }
            }
            return
        }
        deferredStart = nil
        if let seed = deferred.radioSeed { queueRadio(of: seed, forAutoplay: false) }
        if let rating = deferred.rating, ratingGeneration == rating { loadRating(of: deferred.track.id) }
        nowPlaying?.fetchArtworkAndMotion(for: deferred.track, animatedArt: animatedArt)
        if deferred.wantsLyrics {
            if showsLyrics || feedsLyrics {
                loadLyrics()
            } else if lyrics == .loading, lyricsFor == nil {
                lyrics = .idle
            }
        }
    }

    /// Shows the stream's quality, and fills in a length the song lacked.
    func show(_ stream: ResolvedStream) {
        self.stream = stream
        playback.currentPremium = stream.isPremium
        if playback.duration <= 0, let length = stream.duration {
            playback.duration = length
            duration = length
            nowPlaying?.setDuration(length)
        }
        showSegments()
    }

    /// Loads the playing song's lyrics, unless they are shown or loading.
    func loadLyrics() {
        guard let current else {
            lyrics = .idle
            return
        }
        let id = current.id
        let wordsPreferred = showsLyrics
        let picked = lyricsPicks[id].untimed
        let alreadyWordSynced: Bool = if case .loaded(let shown) = lyrics { shown.isWordSynced } else { false }
        let needsUpgrade = wordsPreferred && !lyricsWordsChecked && !alreadyWordSynced && !current.isEpisode && picked.source == nil
        guard lyricsFor != id || needsUpgrade else { return }
        lyricsFor = id
        lyricsWordsChecked = wordsPreferred || current.isEpisode || picked.source != nil
        lyricsLoad?.cancel()
        lyricsLoad = nil
        if current.isEpisode {
            lyrics = .unavailable
            return
        }
        let cached = lyricsCache.value(for: id)
        if let cached, cached.picked == picked, !cached.needsWordUpgrade(wordsPreferred: wordsPreferred) {
            lyricsWordsChecked = cached.wordsChecked
            lyrics = cached.lyrics.map(LyricsState.loaded) ?? .unavailable
            return
        }
        let upgradingShown: Bool = if case .loaded = lyrics {
            needsUpgrade || (cached?.picked == picked && cached?.needsWordUpgrade(wordsPreferred: wordsPreferred) == true && cached?.lyrics != nil)
        } else {
            false
        }
        if !upgradingShown { lyrics = .loading }
        let offline = !showsLyrics && downloads.constrained
        var joined: PrefetchedLyrics?
        if let ahead = lyricsAhead.removeValue(forKey: id) {
            if !offline, ahead.picked == picked, ahead.wordsPreferred || !wordsPreferred {
                joined = ahead
            } else {
                ahead.task.cancel()
            }
        }
        let fetchedPick: LyricsPick
        let fetch: @Sendable () async -> Result<LyricsFetchOutcome, any Error>
        if let joined {
            let joinedTask = joined.task
            fetchedPick = joined.picked
            fetch = {
                await withTaskCancellationHandler {
                    await joinedTask.value
                } onCancel: {
                    joinedTask.cancel()
                }
            }
        } else {
            let planned = lyricsFetch(for: current, offline: offline, wordsPreferred: wordsPreferred)
            fetchedPick = planned.picked
            fetch = { await Result { try await planned.fetch() } }
        }
        lyricsLoad = Task { [weak self] in
            let fetched = await fetch()
            guard let self else { return }
            // Once the state below settles: `prefetchSung` waited for these, or asks itself after a failure.
            defer { prefetchSung() }
            // Kept even when the song has changed meanwhile, for when it plays again.
            if case .success(let found) = fetched {
                remember(
                    found.lyrics, for: id, picked: fetchedPick, provisional: found.provisional,
                    wordsChecked: found.wordsChecked, cacheToDisk: found.cacheToDisk
                )
            }
            guard !Task.isCancelled, lyricsFor == id else { return }
            lyricsLoad = nil
            switch fetched {
            case .success(let found):
                lyricsWordsChecked = found.wordsChecked
                lyrics = found.lyrics.map(LyricsState.loaded) ?? (offline ? .idle : .unavailable)
                // A picked source's none may be a failure, so asked again when shown
                if offline || found.lyrics == nil && fetchedPick.source != nil {
                    lyricsFor = nil
                    lyricsWordsChecked = false
                }
                // Shown or out of Low Data Mode while reading the phone, so asked of the network now
                if offline, wantsLyrics { loadLyrics() }
            case .failure(let error):
                // Asked again when next shown.
                lyricsFor = nil
                lyricsWordsChecked = false
                if case .loaded = lyrics, upgradingShown { return }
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
        guard wantsLyrics else { return }
        let song = localStream(track.id) == nil ? songVersion(for: track.id) ?? track : track
        let id = song.id
        let wordsPreferred = showsLyrics
        let picked = lyricsPicks[id].untimed
        guard id != current?.id else { return }
        if let cached = lyricsCache.peek(id), cached.picked == picked,
           !cached.needsWordUpgrade(wordsPreferred: wordsPreferred) {
            return
        }
        if let existing = lyricsAhead[id] {
            if existing.picked == picked, existing.wordsPreferred || !wordsPreferred { return }
            existing.task.cancel()
            lyricsAhead[id] = nil
        }
        let (fetchedPick, fetch) = lyricsFetch(for: song, wordsPreferred: wordsPreferred)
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
                    found.lyrics, for: id, picked: fetchedPick, provisional: found.provisional,
                    wordsChecked: found.wordsChecked, cacheToDisk: found.cacheToDisk
                )
            }
            prefetchSung()
            return result
        }
        lyricsAhead[id] = PrefetchedLyrics(token: token, picked: fetchedPick, wordsPreferred: wordsPreferred, task: task)
    }

    func nextLyricsDiskGeneration() -> UInt64 {
        lyricsDiskGeneration += 1
        return lyricsDiskGeneration
    }

    /// A picked source's none isn't kept, as its fetch never throws so it may be a failure
    func remember(
        _ found: Lyrics?, for id: String, picked: LyricsPick, provisional: Bool = false,
        wordsChecked: Bool = true, cacheToDisk: Bool = true
    ) {
        guard lyricsPicks[id].untimed == picked, found != nil || picked.source == nil, !provisional else { return }
        let checked = wordsChecked || found?.isWordSynced == true
        lyricsCache.set(CachedLyrics(lyrics: found, picked: picked, wordsChecked: checked), for: id)
        if cacheToDisk {
            let generation = nextLyricsDiskGeneration()
            let disk = lyricsDiskCache
            Task { await disk.save(found, for: id, picked: picked, wordsChecked: checked, generation: generation) }
        }
        // Never persist a line-only Lock Screen fetch to downloads, which have no wordsChecked flag
        if checked { downloads.keepLyrics(found, for: id) }
    }

    func loadRating(of id: String) {
        ratingGeneration += 1
        if rating != .none { rating = .none }
        ratingLoad?.cancel()
        guard signedIn else { return }
        let generation = ratingGeneration
        let music = music
        ratingLoad = Task { [weak self] in
            let result = await Result { try await music.rating(videoId: id) }
            guard let self, ratingGeneration == generation else { return }
            switch result {
            case .success(let found): if rating != found { rating = found }
            case .failure(let error): Logger.playback.debug("could not load the song's rating: \(sentence(for: error), privacy: .public)")
            }
        }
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
