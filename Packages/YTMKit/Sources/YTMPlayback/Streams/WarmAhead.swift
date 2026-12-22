import YTMCore

/// Likely-tap warming on pages and search, dropped as soon as the user leaves or data saving starts
extension PlayerController {
    public var mayFetchAhead: Bool {
        downloads.online == true && !downloads.metered && !downloads.constrained && !savingPower
    }

    var mayPrefetchNext: Bool {
        mayFetchAhead && sleepTimer != .endOfSong
    }

    var mayGuess: Bool {
        jamGuest == nil && mayFetchAhead && downloads.lyrics.onScreen
    }

    /// Revisit optional requests whenever the network or power mode changes
    func followPrefetchPolicy() {
        if mayFetchAhead {
            if deferredPremium { preparePremium() }
            return
        }
        cancelPrefetchNext()
        cancelPrefetchLyrics(except: showsLyrics ? current?.id : nil)
        gapless.sung.cancelNetwork()
        // The gapless request may now be the only way to play on in time
        prefetcher.cancelPending(except: gapless.tried)
        if !mayLoadMarkers, markersLoad != nil {
            markersLoad?.cancel()
            markersLoad = nil
            if markers == nil {
                markersFor = nil
                deferredMarkers = current?.id
                markers = .empty
            }
        }
        if let jamGuest, jamGuest.lookup == nil { cancelJamAhead(jamGuest) }
        if let guess = prefetcher.guess { dropGuess(guess) }
    }

    /// Warms the likeliest tap on a page or search after `guessDelay`, so brief glances fetch nothing
    public func warmGuess(_ track: Track) {
        guard mayGuess, current?.id != track.id else { return }
        if let old = prefetcher.guess, old != track.id { dropGuess(old) }
        prefetcher.guess = track.id
        guessing?.cancel()
        guessing = nil
        guard guessDelay > .zero else {
            resolveAhead(track, guess: true)
            return
        }
        let delay = guessDelay
        guessing = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, prefetcher.guess == track.id, mayGuess else { return }
            guessing = nil
            resolveAhead(track, guess: true)
        }
    }

    /// Cancels both the dwell timer and any in-flight resolve when the page showing the guess goes
    public func dropGuess(_ id: String) {
        guard prefetcher.guess == id else { return }
        prefetcher.guess = nil
        guessing?.cancel()
        guessing = nil
        // A queued song may be waiting on that resolve
        guard !queue.items.contains(where: { $0.id == id }) else { return }
        prefetcher.takePending(id)?.cancel()
    }
}
