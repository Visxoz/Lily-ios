import YTMCore

extension PlayerController {
    /// Previous playback state held while Replay's soundtrack plays so closing restores the user's queue
    enum StorySoundtrack {
        case adopted
        case saved(Saved)

        struct Saved {
            /// Var so a long playlist still loading keeps landing here rather than in Replay's queue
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
    }

    /// True while a Replay soundtrack is active, whether temporary or adopted
    public var hasStorySoundtrack: Bool {
        storySoundtrack != nil
    }

    /// True while Replay plays its own temporary soundtrack queue, false for idle or an adopted track
    public var isPlayingStorySoundtrack: Bool {
        if case .saved = storySoundtrack { return true }
        return false
    }

    /// True when the active Replay soundtrack is playing and not muted
    public var isStorySoundtrackAudible: Bool {
        guard storySoundtrack != nil else { return false }
        let muted = storySoundtrackMuteOverride ?? settings.value.muted
        return isPlaying && !muted
    }

    /// Starts Replay's soundtrack from the user's top songs, saving the active queue to restore on close
    @discardableResult
    public func beginStorySoundtrack(_ tracks: [Track]) -> Bool {
        guard castLink == nil, casting == nil else { return false }
        if storySoundtrack != nil { return true }
        var seen = Set<String>()
        seen.reserveCapacity(tracks.count)
        let allowed = tracks.filter { seen.insert($0.id).inserted }.leavingOut(settings.blocked)
        if let first = allowed.first, current?.id == first.id, isPlaying {
            storySoundtrack = .adopted
            return true
        }
        let localOnly = downloads.online != true || downloads.constrained || (downloads.metered && !isPlaying)
        let candidates = localOnly ? allowed.filter { localStream($0.id) != nil } : allowed
        guard let lead = candidates.first else { return false }
        if current?.id == lead.id, isPlaying {
            storySoundtrack = .adopted
            return true
        }
        // Flush what was heard of the outgoing song once before Replay takes over
        if isPlaying { countHeard() }
        let saved = StorySoundtrack.Saved(
            queue: queue,
            current: current,
            position: sessionPosition > 0 ? sessionPosition : playback.heldPosition,
            duration: playback.duration,
            wasPlaying: isPlaying,
            wasPlayRecorded: playback.started || playback.playRecorded == playback.generation,
            loopStart: loopStart,
            loopEnd: loopEnd,
            smart: smart,
            pickedId: pickedId
        )
        if playback.started {
            recorder.pauseNowPlaying()
            recorder.flushWatch(.now, paused: true, reporting: reportsToYouTube, onScreen: downloads.lyrics.onScreen)
        }
        // Saved now, as writes are off for the whole of Replay and an app kill would restore an old place
        sessionSaving.cancel()
        writeSession()
        storySoundtrack = .saved(saved)
        cancelStoryTrackWork()
        playback.forceFree = nil
        playback.skipWaits = nil
        pickedId = nil
        clearLoopState()
        audio.setLoop(nil)
        // Fresh queue keeps any user-queued entries intact on the saved snapshot
        queue = Queue<Track>()
        queue.set(items: candidates, start: 0, shuffle: false)
        if settings.value.muted {
            stop()
            resetStoryTrackState()
            current = lead
            playback.duration = lead.seconds
            duration = lead.seconds
            playback.heldPosition = 0
            resetRating(to: lead)
            nowPlaying?.show(lead, duration: duration, animatedArt: .off, fetching: false, maxArtworkEdge: ImagePipeline.cardEdge)
            applySpeed()
            publishPlayback(at: 0)
            return true
        }
        startCurrent(blending: true)
        return true
    }

    /// Toggles soundtrack audibility, pausing a temporary soundtrack and muting an adopted track
    public func toggleStorySoundtrackMute() {
        guard let soundtrack = storySoundtrack else { return }
        let audible = isStorySoundtrackAudible
        switch soundtrack {
        case .adopted:
            if audible {
                setStorySoundtrackMuteOverride(true)
            } else {
                setStorySoundtrackMuteOverride(false)
                if !isPlaying { setPaused(false, user: true) }
            }
        case .saved:
            if audible {
                setPaused(true, user: true)
            } else {
                if storySoundtrackMuteOverride ?? settings.value.muted { setStorySoundtrackMuteOverride(false) }
                if !isPlaying { setPaused(false, user: true) }
            }
        }
    }

    /// Pauses a temporary soundtrack while backgrounded and resumes on return unless the user muted or a timer fired
    public func setStorySoundtrackBackgrounded(_ backgrounded: Bool) {
        guard case .saved(var saved) = storySoundtrack else { return }
        if backgrounded {
            guard isPlaying else { return }
            saved.pausedForBackground = true
            storySoundtrack = .saved(saved)
            setPaused(true, user: false)
        } else {
            guard saved.pausedForBackground else { return }
            saved.pausedForBackground = false
            storySoundtrack = .saved(saved)
            if !saved.sleepTimerFired, !isPlaying { setPaused(false, user: false) }
        }
    }

    /// Restores whatever queue and playback position the user had before opening Replay, `resuming` false leaves it paused
    public func endStorySoundtrack(resuming: Bool = true) {
        guard let active = storySoundtrack else { return }
        guard case .saved(let saved) = active else { return cancelStorySoundtrack() }
        // Keep the soundtrack flag armed while stopping so recorder and episode state stay untouched
        stop()
        cancelStorySoundtrack()
        restoreSavedSoundtrack(saved, resuming: resuming)
    }

    /// Drops Replay ownership without restoring the old queue when external playback takes over
    func cancelStorySoundtrack() {
        guard storySoundtrack != nil else { return }
        storySoundtrack = nil
        if storySoundtrackMuteOverride != nil { storySoundtrackMuteOverride = nil }
        if audio.isMuted != settings.value.muted { audio.isMuted = settings.value.muted }
    }

    /// A user's play or pause, from the app or the Lock Screen, outranks resuming on return to the app
    func noteStoryUserPlayOrPause() {
        guard case .saved(var saved) = storySoundtrack, saved.pausedForBackground else { return }
        saved.pausedForBackground = false
        storySoundtrack = .saved(saved)
    }

    /// Remembers when a timed sleep fires during Replay so closing leaves the restored song paused
    func noteStorySleepTimerFired() {
        guard case .saved(var saved) = storySoundtrack else { return }
        saved.sleepTimerFired = true
        saved.pausedForBackground = false
        storySoundtrack = .saved(saved)
    }

    private func setStorySoundtrackMuteOverride(_ muted: Bool) {
        if storySoundtrackMuteOverride != muted { storySoundtrackMuteOverride = muted }
        if audio.isMuted != muted { audio.isMuted = muted }
    }

    /// Leaves a long playlist loading and a play still on its way alone, as either belongs to the user's queue
    private func cancelStoryTrackWork() {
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

    private func resetStoryTrackState() {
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

    private func restoreSavedSoundtrack(_ saved: StorySoundtrack.Saved, resuming: Bool) {
        cancelStoryTrackWork()
        resetStoryTrackState()
        pickedId = saved.pickedId
        smart = saved.smart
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
