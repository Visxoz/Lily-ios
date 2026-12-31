import Foundation
import os
import YTMCore

extension PlayerController {
    /// Rates `track` (nil for the one playing), or takes the rating back if it already had it.
    /// Disliking the playing song skips it. Signed in only.
    public func rate(_ requested: Rating, track: Track? = nil) {
        guard let track = track ?? current else { return }
        let id = track.id
        let playing = id == current?.id
        // YouTube still has the like a held unlike took, so liking again just drops that
        let held = heldUnlikes.removeValue(forKey: id) != nil
        if held, requested == .like {
            putBackRating(.like, over: .none, of: id)
            // Replaces the unlike's toast, whose Undo no longer applies
            return say(String(localized: "Added to your liked songs"))
        }
        let before: Rating = held ? .like : playing ? self.rating : settings.rating(of: track)
        let rating = requested == before ? .none : requested
        settings.setRating(rating, for: id)
        // Before the skip, so it lands on a song kept
        if rating == .dislike, settings.value.skipDisliked { leaveOut(Blocked(songs: [id])) }
        if playing { showRating(rating, of: id) }
        let sent = sendRating(rating, of: track, before: before, playing: playing)
        Task { [weak self] in
            let error = await sent.value
            guard let self else { return }
            if let error {
                putBackRating(before, over: rating, of: id)
                return say(String(localized: "Couldn't rate the song: \(sentence(for: error))"))
            }
            let message = switch (rating, before) {
            case (.like, _): String(localized: "Added to your liked songs")
            case (.dislike, _): String(localized: "Disliked")
            case (.none, .dislike): String(localized: "Dislike removed")
            case (.none, .none): String(localized: "Rating removed")
            case (.none, .like): String(localized: "Removed from your liked songs")
            }
            say(message)
        }
    }

    /// Shows `rating` on `id` at once, skipping it when it's playing and disliked
    public func showRating(_ rating: Rating, of id: String) {
        settings.setRating(rating, for: id)
        guard id == current?.id else { return }
        ratingGeneration += 1
        deferredRating = nil
        if self.rating != rating { self.rating = rating }
        if rating == .dislike { skip(past: id) }
    }

    /// Undone unless rated again meanwhile, and on the player unless it has moved on
    public func putBackRating(_ before: Rating, over rating: Rating, of id: String) {
        guard settings.ratings[id] == rating else { return }
        settings.setRating(before, for: id)
        if current?.id == id, self.rating == rating { self.rating = before }
    }

    /// Shows what this session or the song's list knows while its own lookup waits, the old account's never
    func resetRating(to track: Track?) {
        ratingGeneration += 1
        deferredRating = nil
        let known: Rating = signedIn ? track.map { settings.rating(of: $0) } ?? Rating.none : Rating.none
        if rating != known { rating = known }
        ratingLoad?.cancel()
    }

    /// Sends `rating` in tap order, so the last one tapped is the one YouTube keeps, answering its refusal. One made
    /// offline or overtaken by an account switch is kept for later. A finished task frees the one it waited on.
    public func sendRating(_ rating: Rating, of track: Track, before: Rating, playing: Bool) -> Task<(any Error)?, Never> {
        let (music, account) = (music, account)
        let previous = lastRating
        let sent = Task { [weak self] () -> (any Error)? in
            _ = await previous?.value
            do {
                try await music.rate(videoId: track.id, rating, as: account)
            } catch where error is CancellationError || (error as? YTMError)?.kind == .network {
                guard let self, let account else { return error }
                keep(KeptRating(account: account, track: track, rating: rating))
                return nil
            } catch {
                return error
            }
            guard let self else { return nil }
            if let account { dropKeptRating(of: track.id, account: account) }
            // A song not playing may have been liked unseen, so any other rating unloves it, harmless if it wasn't
            rated(track, rating, by: account, loves: rating == .like || before == .like || !playing)
            sendKeptRatings()
            return nil
        }
        lastRating = sent
        return sent
    }

    /// YouTube has `rating`, `loves` false to leave the scrobblers out
    func rated(_ track: Track, _ rating: Rating, by rater: String?, loves: Bool = true) {
        // Answered after an account switch, it's no part of this one's library
        if rater == nil || rater == account {
            libraryRevision += 1
            downloads.rated(track, rating)
        }
        if loves { recorder.love(track, rating == .like) }
    }

    /// Once every rating sent so far is answered
    public func ratingsSettled() async {
        _ = await lastRating?.value
    }

    func loadRating() {
        guard let current else { return }
        resetRating(to: current)
        guard signedIn else { return }
        let (id, listed) = (current.id, current.rating)
        guard downloads.online != false else {
            deferredRating = id
            return
        }
        let generation = ratingGeneration
        let music = music
        ratingLoad = Task { [weak self] in
            // Asked before one on its way lands, YouTube would answer without it
            await self?.ratingsSettled()
            let result = await Result { try await music.rating(videoId: id) }
            guard let self, ratingGeneration == generation else { return }
            switch result {
            case .success(let asked):
                // A timeout on a network that never dropped leaves no change to wait for
                sendKeptRatings()
                // YouTube still has the like a held unlike took
                let found = heldUnlikes[id] == nil ? keptRating(of: id) ?? asked : Rating.none
                if rating != found { rating = found }
                // Kept only when its list was wrong, so the map stays small
                if found != listed || settings.ratings[id] != nil { settings.setRating(found, for: id) }
                if found == .dislike, settings.value.skipDisliked {
                    // Catches songs whose rows didn't say, unless picked by hand
                    leaveOutFound(Blocked(songs: [id]), of: [id])
                }
            case .failure(let error): Logger.playback.debug("could not load the song's rating: \(sentence(for: error), privacy: .public)")
            }
        }
    }

    /// Runs a rating lookup skipped while offline once the connection returns and the track is still current
    func runDeferredRating() {
        guard let id = deferredRating, current?.id == id, signedIn, downloads.online != false else { return }
        deferredRating = nil
        loadRating()
    }
}
