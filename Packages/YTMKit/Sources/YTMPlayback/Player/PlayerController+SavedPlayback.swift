import YTMCore

extension PlayerController {
    struct SavedPlayback {
        /// Var so a long playlist still loading keeps landing here rather than in the temporary one
        var queue: Queue<Track>
        let current: Track?
        let position: Double
        let duration: Double
        let wasPlaying: Bool
        let wasPlayRecorded: Bool
        let loopStart: Double?
        let loopEnd: Double?
        let smart: SmartShuffle
        let pickedId: String?
        var pausedForBackground = false
        var sleepTimerFired = false
    }

    func savePlayback() -> SavedPlayback {
        if isPlaying { countHeard() }
        let saved = SavedPlayback(
            queue: queue,
            current: current,
            position: sessionPosition > 0 ? sessionPosition : playback.heldPosition,
            duration: playback.duration,
            wasPlaying: isPlaying,
            wasPlayRecorded: playback.started && playback.recordOnResume != playback.generation || playback.playRecorded == playback.generation,
            loopStart: loopStart,
            loopEnd: loopEnd,
            smart: smart,
            pickedId: pickedId
        )
        if playback.started {
            recorder.pauseNowPlaying()
            recorder.flushWatch(.now, paused: true, reporting: reportsToYouTube, onScreen: downloads.lyrics.onScreen)
        }
        // This is the last write until the user gets their queue back
        sessionSaving.cancel()
        writeSession()
        return saved
    }

    func takeOverQueue() {
        cancelTrackWork()
        playback.forceFree = nil
        playback.skipWaits = nil
        pickedId = nil
        clearLoopState()
        audio.setLoop(nil)
        queue = Queue<Track>()
    }

    /// Leaves a long playlist loading and a play still on its way alone, as either belongs to the user's queue
    private func cancelTrackWork() {
        resetQueueWork()
        resolving?.cancel()
        lyricsLoad?.cancel()
        lyricsLoad = nil
        markersLoad?.cancel()
        markersLoad = nil
        ratingLoad?.cancel()
        ratingLoad = nil
        extending = nil
        autoplay = nil
        reopenWait?.cancel()
        reopenWait = nil
        sessionResume?.cancel()
        sessionResume = nil
        dropQueuedNext()
        forgetSegments()
        deferredMarkers = nil
        deferredRating = nil
    }

    func resetTrackState() {
        playback.generation += 1
        presentations += 1
        playback.skipWaits = nil
        playback.forceFree = nil
        playback.currentPremium = false
        owedRating = nil
        if stream != nil { stream = nil }
        lyricsFor = nil
        if lyrics != .idle { lyrics = .idle }
        markersFor = nil
        if markers != nil { markers = nil }
        if markersError != nil { markersError = nil }
        if motionClip != nil { motionClip = nil }
    }

    private func restoreLoopState(start: Double?, end: Double?) {
        if loopStart != start { loopStart = start }
        if loopEnd != end { loopEnd = end }
        if let loop { audio.setLoop(loop) }
    }

    func restorePlayback(_ saved: SavedPlayback, resuming: Bool) {
        cancelTrackWork()
        resetTrackState()
        pickedId = saved.pickedId
        smart = saved.smart
        smart.abandonFetch()
        queue = saved.queue
        // Clear current first so startCurrent sees a new song and refreshes metadata cleanly
        current = nil
        if let track = saved.current {
            // A call still going leaves it paused for its end to resume, unless it's meant to stay paused anyway
            let wanted = resuming && saved.wasPlaying && !saved.sleepTimerFired
            if !wanted { forgetInterruptionResume() }
            let shouldResume = wanted && !awaitsInterruptionResume
            playback.resume = (track.id, saved.position)
            playback.duration = saved.duration
            playback.heldPosition = saved.position
            duration = saved.duration
            lastSeek = Seek(count: lastSeek.count + 1, to: saved.position)
            if shouldResume {
                startCurrent()
                if saved.wasPlayRecorded { playback.playRecorded = playback.generation }
                restoreLoopState(start: saved.loopStart, end: saved.loopEnd)
            } else {
                current = track
                resetRating(to: track)
                if signedIn { loadRating(of: track.id) }
                if showsLyrics { loadLyrics() }
                restoreLoopState(start: saved.loopStart, end: saved.loopEnd)
                nowPlaying?.show(track, duration: duration, animatedArt: animatedArt, fetching: false)
                applySpeed()
                if saved.wasPlayRecorded { playback.playRecorded = playback.generation }
                publishPlayback(at: saved.position)
            }
        } else {
            clearLoopState()
            audio.setLoop(nil)
            resetRating(to: nil)
            playback.resume = nil
            playback.duration = 0
            playback.heldPosition = 0
            duration = 0
            applySpeed()
            nowPlaying?.clear()
        }
        persistSoon()
    }
}
