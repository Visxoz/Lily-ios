import YTMCore

/// Songs read ahead so a dead spot doesn't stop the music
extension PlayerController {
    /// So skimming reads nothing
    private static let readAheadAfter = 15.0
    static let readAheadSongs = 2
    /// A long mix is left to stream
    private static let readAheadMaxBytes: Int64 = 30_000_000

    var mayFetchAhead: Bool {
        downloads.online == true && !downloads.metered && !downloads.constrained && !savingPower
    }

    var mayGuess: Bool {
        mayFetchAhead && downloads.lyrics.onScreen
    }

    /// Stops what's under way once work ahead is barred
    func stopFetchingAheadIfBarred() {
        guard !mayFetchAhead else { return }
        prefetcher.stopReadingAhead()
        if let guess = prefetcher.guess { dropGuess(guess) }
    }

    /// Warms the likeliest tap on a page or search
    public func warmGuess(_ track: Track) {
        guard mayGuess, current?.id != track.id else { return }
        if let old = prefetcher.guess, old != track.id { dropGuess(old) }
        prefetcher.guess = track.id
        resolveAhead(track, guess: true)
    }

    /// For when the page showing the guess goes
    public func dropGuess(_ id: String) {
        guard prefetcher.guess == id else { return }
        prefetcher.guess = nil
        // A queued song may be waiting on that resolve
        guard !queue.items.contains(where: { $0.id == id }) else { return }
        prefetcher.takePending(id)?.cancel()
    }

    /// Each tick, starting again only when the songs ahead change
    func readAhead() {
        guard let itemID = playback.itemID, isAdvancing, mayFetchAhead,
              recorder.heardSeconds >= Self.readAheadAfter, audio.bufferedFraction >= 1,
              let index = queue.currentIndex, let playing = stream else { return }
        // A song count includes the playing one
        let count = if repeatMode == .one {
            0
        } else if case .songs(let left)? = sleepTimer {
            max(0, min(left - 1, Self.readAheadSongs))
        } else {
            Self.readAheadSongs
        }
        let upcoming = Array(queue.items.dropFirst(index + 1).prefix(count))
        let key = [itemID] + upcoming.map(\.id)
        guard prefetcher.readingAhead?.key != key else { return }
        prefetcher.stopReadingAhead()
        // The engine refuses warm-ups during a whole read
        if let next = queue.peekNext(repeat: repeatMode), let kept = prefetcher.kept(next.id) { warm(next, kept.stream) }
        // A file on the phone takes none of the play cache
        let besides = playing.url.isFileURL ? 0 : playing.contentLength
        let task = Task<Void, Never> { [weak self] in await self?.readWhole(upcoming, besides: besides) ?? () }
        prefetcher.readingAhead = (key, task)
    }

    /// Stops at a video, as its song version may play instead
    private func readWhole(_ upcoming: [Track], besides playing: Int64) async {
        var held = playing
        for track in upcoming where localStream(track.id) == nil {
            guard !track.isVideo, gapless.queued?.trackID != track.id else { return }
            // So a skip meanwhile waits on it and it is kept however this ends
            var stream = prefetcher.kept(track.id)?.stream
            if stream == nil {
                resolveAhead(track)
                stream = try? await prefetcher.pendingTask(track.id)?.value
            }
            guard let stream, !Task.isCancelled, stream.contentLength <= Self.readAheadMaxBytes else { return }
            held += stream.contentLength
            guard held <= audio.cacheLimitBytes, let item = try? audioItem(for: track, stream: stream),
                  await audio.warmWhole(item) else { return }
        }
    }
}
