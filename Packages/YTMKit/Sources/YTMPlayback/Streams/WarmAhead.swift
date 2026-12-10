import YTMCore

/// Likely-tap warming on pages and search, dropped as soon as the user leaves or data saving starts
extension PlayerController {
    var mayFetchAhead: Bool {
        downloads.online == true && !downloads.metered && !downloads.constrained && !savingPower
    }

    var mayGuess: Bool {
        mayFetchAhead && downloads.lyrics.onScreen
    }

    /// Stops speculative work once Low Data Mode, Low Power Mode or a metered network bars it
    func stopFetchingAheadIfBarred() {
        if downloads.constrained || savingPower { cancelPrefetchNext() }
        if !wantsLyrics || savingPower { cancelPrefetchLyrics() }
        if downloads.constrained, markersLoad != nil {
            markersLoad?.cancel()
            markersLoad = nil
            if markers == nil {
                markersFor = nil
                deferredMarkers = current?.id
                markers = .empty
            }
        }
        guard !mayFetchAhead else { return }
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
