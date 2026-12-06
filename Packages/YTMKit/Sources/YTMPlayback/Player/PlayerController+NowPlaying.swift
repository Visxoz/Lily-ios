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

    /// Only a new song, not one shown again as on repeat or a retry, reloads its rating and lyrics.
    func present(_ track: Track, at position: Double) {
        let newSong = current?.id != track.id
        current = track
        presentations += 1
        forgetSegments()
        // Shown now, the engine takes it as the item loads
        updateShowSpeed()
        // Now not next tick, so the new song gets the network
        prefetcher.stopReadingAhead()
        // The autoplay radio goes with its seed until playback reaches it
        if let start = autoplayed?.entries?.lowerBound, let at = queue.currentIndex, queue.entries[at].id >= start {
            autoplayed = nil
        }
        duration = playback.duration
        playback.heldPosition = position
        isPlaying = true
        nowPlaying?.show(track, duration: duration, animatedArt: animatedArt)
        persistSoon()
        if newSong {
            loadRating(of: track.id)
            lyricsLoad?.cancel()
            lyricsFor = nil
            lyrics = .idle
            markersLoad?.cancel()
            markersFor = nil
            markers = nil
            markersError = nil
        }
        if showsLyrics || feedsLyrics { loadLyrics() }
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
        guard lyricsFor != id else { return }
        lyricsFor = id
        lyricsLoad?.cancel()
        if current.isEpisode {
            lyrics = .unavailable
            return
        }
        if let cached = lyricsCache[id] {
            lyrics = cached.map(LyricsState.loaded) ?? .unavailable
            return
        }
        lyrics = .loading
        let offline = !showsLyrics && downloads.constrained
        let (picked, fetch) = lyricsFetch(for: current, offline: offline)
        lyricsLoad = Task { [weak self] in
            let fetched = await Result { try await fetch() }
            let result = fetched.map { $0.lyrics }
            guard let self else { return }
            // Once the state below settles: `prefetchSung` waited for these, or asks itself after a failure.
            defer { prefetchSung() }
            // Kept even when the song has changed meanwhile, for when it plays again.
            if case .success(let found) = fetched { remember(found.lyrics, for: id, picked: picked, provisional: found.provisional) }
            guard !Task.isCancelled, lyricsFor == id else { return }
            switch result {
            case .success(let found):
                lyrics = found.map(LyricsState.loaded) ?? (offline ? .idle : .unavailable)
                // A picked source's none may be a failure, so asked again when shown
                if offline || found == nil && picked.source != nil { lyricsFor = nil }
                // Shown or out of Low Data Mode while reading the phone, so asked of the network now
                if offline, wantsLyrics { loadLyrics() }
            case .failure(let error):
                // Asked again when next shown.
                lyricsFor = nil
                lyrics = .failed(String(localized: "Couldn't load lyrics: \(sentence(for: error))"))
            }
        }
    }

    /// Fetches the next song's lyrics ahead, only while lyrics are on screen: for a streamed video, its known
    /// song version's, which plays in its place.
    func prefetchLyrics(of track: Track) {
        guard wantsLyrics else { return }
        let song = localStream(track.id) == nil ? songVersion(for: track.id) ?? track : track
        let id = song.id
        guard id != current?.id, lyricsCache[id] == nil, lyricsAhead.insert(id).inserted else { return }
        let (picked, fetch) = lyricsFetch(for: song)
        Task { [weak self] in
            // Not `try?`, which would fold a song without lyrics into a failure.
            let result = await Result { try await fetch() }
            self?.lyricsAhead.remove(id)
            if case .success(let found) = result { self?.remember(found.lyrics, for: id, picked: picked, provisional: found.provisional) }
            self?.prefetchSung()
        }
    }

    /// A picked source's none isn't kept, as its fetch never throws so it may be a failure
    func remember(_ found: Lyrics?, for id: String, picked: LyricsPick, provisional: Bool = false) {
        guard lyricsPicks[id].untimed == picked, found != nil || picked.source == nil, !provisional else { return }
        lyricsCache.keep(found, for: id, limit: Self.lyricsCacheLimit)
        downloads.keepLyrics(found, for: id)
    }

    func loadRating(of id: String) {
        ratingGeneration += 1
        rating = .none
        ratingLoad?.cancel()
        guard signedIn else { return }
        let generation = ratingGeneration
        let music = music
        ratingLoad = Task { [weak self] in
            let result = await Result { try await music.rating(videoId: id) }
            guard let self, ratingGeneration == generation else { return }
            switch result {
            case .success(let found): rating = found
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
