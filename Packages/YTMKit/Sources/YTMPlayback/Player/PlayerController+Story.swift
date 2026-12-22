import YTMCore

extension PlayerController {
    /// Previous playback state held while Replay's soundtrack plays so closing restores the user's queue
    enum StorySoundtrack {
        case adopted
        case saved(SavedPlayback)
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
        guard jam == nil, castLink == nil, casting == nil else { return false }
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
        storySoundtrack = .saved(savePlayback())
        takeOverQueue()
        queue.set(items: candidates, start: 0, shuffle: false)
        if settings.value.muted {
            stop()
            resetTrackState()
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
        restorePlayback(saved, resuming: resuming)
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
}
