import Foundation
import os
import YTMAudio
import YTMCore

extension ContinuousClock.Instant {
    /// Late means iOS suspended the app, which mustn't then play by itself
    var overslept: Bool { .now - self > .seconds(2) }
}

extension PlayerController {
    /// Pressing previous later than this into a song restarts it instead.
    static let restartAfterSeconds = 3.0
    /// Seconds an episode skips back and on, as Podcasts does
    public static let episodeSkips = (back: 15.0, forward: 30.0)
    /// Opening a song again after its connection dropped, each try waiting `reopenAfter` longer than the last.
    static let maxReopens = 3
    static let reopenAfter = Duration.seconds(5)
    /// An output iOS refused is tried every `reopenOutputAfter` for about half a minute
    static let maxOutputReopens = 30
    static let reopenOutputAfter = Duration.seconds(1)

    public func togglePlayPause() {
        setPaused(isPlaying)
    }

    /// At the queue's end with autoplay on, plays on into a radio of the last. The song is chosen, so earlier
    /// failures no longer count towards the run that stops playback.
    public func next() {
        if jamGuest != nil { return requestJamControl(.next) }
        playback.failures = 0
        // Only if it moves on, so a Next that stays put leaves the count
        if queue.peekNext(user: true, repeat: repeatMode) != nil || (settings.value.autoplay && queue.current?.seedsRadio == true) {
            countSleepSong()
        }
        next(user: true, blending: true)
    }

    /// Skips a song disliked or blocked with the radio autoplay queued from it, at the end of the queue or a repeat of
    /// it alone stopping on it until a radio on its way lands, rather than restarting it or autoplaying a radio of it
    func skip(past id: String) {
        if jamGuest != nil { return sitOutJamSong() }
        dropAutoplayRadio(of: id)
        guard let upcoming = queue.peekNext(user: true, repeat: repeatMode), upcoming.id != id else {
            autoplay?.cancel()
            flushPendingRadio()
            playback.skipWaits = playback.extending ? playback.generation : nil
            stop()
            return
        }
        next()
    }

    /// The radio cancelled never gets to say it is done, so the end of the queue may ask for one again.
    func cancelExtending() {
        extending?.cancel()
        deferredStart?.radioSeed = nil
        playback.extending = false
        playback.skipWaits = nil
    }

    /// A restart counts as a new play.
    public func previous() {
        if jamGuest != nil { return requestJamControl(.previous) }
        if sessionPosition > Self.restartAfterSeconds {
            wakeFromSleepFade()
            seek(to: 0)
            if playback.started { recordPlay() }
            return
        }
        if queue.back(repeat: repeatMode) != nil {
            flushPendingRadio()
            playback.failures = 0
            startCurrent(blending: true)
        }
    }

    public func jump(to index: Int) {
        if jamGuest != nil { return requestJamJump(to: index) }
        if queue.jump(to: index) != nil {
            flushPendingRadio()
            forgetCurrentRefusal()
            playback.failures = 0
            startCurrent(blending: true)
        }
    }

    /// Kept short of the song's very end. With nothing loaded yet, or while it is opened again, it starts there.
    public func seek(to seconds: Double) {
        if jamGuest != nil { return requestJamSeek(to: seconds) }
        if castLink != nil {
            castSeek(to: seconds)
            return
        }
        // Parts from where it lands play again so get skipped again
        if !skipping.passed.isEmpty { skipping.passed = skipping.passed.filter { $0 < seconds } }
        move(to: seconds)
        watchLossless(seeked: true)
    }

    /// Laps from `loopStart`, or the song's start, to `loopEnd` once there is one
    public var loop: ClosedRange<Double>? {
        loopEnd.map { (loopStart ?? 0)...$0 }
    }

    /// Nil for both clears it. Ignored while casting, and turned down with a toast for one under `AudioPlayer.shortestLoop`
    public func setLoop(start: Double?, end: Double?) {
        guard jam == nil, castLink == nil else { return }
        guard end.map({ $0 - max(start ?? 0, 0) >= AudioPlayer.shortestLoop }) != false else {
            say(String(localized: "A loop's end needs to be at least 2 seconds after its start"))
            return
        }
        let previousLoop = loop
        let clampedStart = start.map { max($0, 0) }
        if loopStart != clampedStart { loopStart = clampedStart }
        if loopEnd != end { loopEnd = end }
        let currentLoop = loop
        if currentLoop != previousLoop {
            audio.setLoop(currentLoop)
            armSegmentSkip(at: currentTime)
        }
    }

    func seekTarget(_ seconds: Double) -> Double {
        let length = playback.duration
        return length > 0 ? max(min(seconds, length - 0.5), 0) : max(seconds, 0)
    }

    /// A seek that leaves the parts already skipped be, for a skip and its Undo
    func move(to seconds: Double, blending: Bool = false) {
        guard let current else { return }
        let target = seekTarget(seconds)
        if playback.itemID == nil || playback.reopening(current.id) { playback.resume = (current.id, target) }
        recorder.seeked()
        if !playback.started { playback.heldPosition = target }
        if playback.itemID != nil { audio.seek(to: target, blending: blending && settings.value.fadeOnSkip) }
        lastSeek = Seek(count: lastSeek.count + 1, to: target)
        publishPlayback(at: target)
        armSegmentSkip(at: target)
    }

    /// Back when negative, from where it plays or will start
    public func skip(by seconds: Double) {
        seek(to: currentTime + seconds)
    }

    /// The device playing went away: pauses rather than carrying on through another, keeping the queue and
    /// position, so Play carries on through whatever plays now.
    func outputUnplugged() {
        // The Cast device plays on whatever the phone's own output does
        guard settings.value.pauseOnUnplug, isPlaying || resumesAfterListening || jam != nil, castLink == nil else { return }
        setPaused(true, user: jam == nil)
        say(String(localized: "Paused, as the device playing was unplugged"))
    }

    func volumeTurnedDown() {
        guard settings.value.pauseAtZeroVolume, isPlaying || resumesAfterListening || jam != nil, castLink == nil else { return }
        setPaused(true, user: jam == nil)
        say(String(localized: "Paused, as the volume was turned all the way down"))
    }

    /// Playing, or due to by itself, as when listening ends or a Jam's host presses play
    var playsUnlessPaused: Bool {
        isPlaying || resumesAfterListening || (jamGuest != nil && jam?.pausedHere == false)
    }

    /// The system took the sound, as for a call, true if its end should bring the music back
    func pauseForInterruption() -> Bool {
        forgetCarryOn()
        // The Cast device plays on through a call here
        guard castLink == nil else { return false }
        // A second notice, as when the phone locks mid-call, keeps the first's resume
        guard playsUnlessPaused else {
            noteJamPause(true, user: false)
            return false
        }
        setPaused(true, user: jam == nil)
        return true
    }

    /// Play with nothing loaded or a reopen waiting starts the song at once, `user` false for the system's own resumes
    public func setPaused(_ paused: Bool, user: Bool = true) {
        if let jamGuest { return pauseJamGuest(jamGuest, paused: paused, user: user) }
        noteJamPause(paused, user: user)
        setLocalPause(paused, user: user)
    }

    func setLocalPause(_ paused: Bool, user: Bool) {
        guard current != nil else { return }
        // A play or pause since a call or listening began outranks resuming when it ends
        forgetInterruptionResume()
        if castLink != nil {
            castSetPaused(paused)
            return
        }
        if user { noteStoryUserPlayOrPause() }
        if !paused, user { wakeFromSleepFade() }
        if !paused, isStopped || (playback.reopen != nil && playback.itemID == nil) {
            // Replayed, as after stopping at the queue's end.
            playback.failures = 0
            // So a later drop may carry on again, `carryOn` marks its own after this
            playback.carriedOn = nil
            forgetCurrentRefusal()
            startCurrent()
            return
        }
        sessionResume?.cancel()
        sessionResume = nil
        if paused {
            forgetCarryOn()
            // What was heard since the last tick, up to a second
            if isPlaying { countHeard() }
            audio.pause()
            markAudioRouteStale()
        } else if playback.itemID != nil {
            if let activating = activateAudioSession() {
                let generation = playback.generation
                sessionResume = Task { [weak self] in
                    _ = await activating.value
                    guard let self, !Task.isCancelled, playback.generation == generation, isPlaying else { return }
                    sessionResume = nil
                    audio.resume()
                }
            } else {
                audio.resume()
            }
        }
        if isPlaying != !paused { isPlaying = !paused }
        if paused {
            recorder.pauseNowPlaying()
            if prefetchPending != nil {
                prefetchPending?.task.cancel()
                prefetchPending = nil
                prefetchDeferredOnPause = true
            }
            // Open lyrics shouldn't stay stuck loading if paused before first sound
            if deferredStart?.wantsLyrics == true, showsLyrics {
                deferredStart?.wantsLyrics = false
                loadLyrics()
            }
            recorder.flushWatch(.now, paused: true, reporting: reportsToYouTube, onScreen: downloads.lyrics.onScreen)
            keepEpisodePosition()
        } else {
            if playback.started { resumeRecordedPlay() }
            if prefetchDeferredOnPause || jamGuest != nil {
                prefetchDeferredOnPause = false
                if playback.started { prefetchNext() }
            } else if playback.started {
                prefetchSung()
            }
            if deferredStart != nil, afterStart == nil, playback.reopen == nil {
                armAfterStart(delay: playback.itemID != nil ? afterStartDelay : initialAfterStartDelay)
            }
        }
        updateBuffering()
        if !segments.isEmpty { armSegmentSkip(at: currentTime) }
        publishPlayback()
    }

    /// With `user` false the song played through, which ends the run of failures.
    func next(user: Bool, blending: Bool = false) {
        if let jamGuest { return jamSongEnded(jamGuest) }
        if !user { playback.failures = 0 }
        if queue.advance(user: user, repeat: repeatMode) != nil {
            flushPendingRadio()
            startCurrent(blending: blending)
            return
        }
        guard !isPlayingStorySoundtrack, settings.value.autoplay, !queue.isEmpty, let current = queue.current, current.seedsRadio else {
            if !user { stopAtQueueEnd() }
            return
        }
        // Counted at the tap, so an unplug while the radio loads still keeps a Jam's host paused
        if blending, jam?.isHost == true { noteJamPause(false, user: true) }
        let seed = current.id
        let generation = playback.generation
        // Paused while the radio loads it stays paused, though Next pressed while paused plays
        let wasPlaying = isPlaying
        let music = music
        flushPendingRadio()
        let pending = playback.extending ? extending : nil
        autoplay?.cancel()
        autoplay = Task { [weak self] in
            // The radio queued as this queue's last song started may still be loading; it is waited for rather than
            // asked for a second time.
            if let pending {
                await pending.value
                guard let self, !Task.isCancelled, playback.generation == generation else { return }
                if queue.advance(user: true, repeat: repeatMode) != nil {
                    startCurrent(blending: blending && jamWantsSound, playing: isPlaying || !wasPlaying)
                    return
                }
            }
            guard !Task.isCancelled, self?.playback.generation == generation else { return }
            let offline = self?.downloads.online == false
            // An exhausted radio may still have downloads to play offline
            if !offline, let self, exhaustedAutoplaySeed == seed { return stopAtQueueEnd() }
            let result = offline ? nil : await Result { try await music.radio(videoId: seed) }
            // The playback generation, not the queue's revision: the radio queued as the last song started may have
            // just extended it.
            guard let self, !Task.isCancelled, playback.generation == generation else { return }
            switch result {
            case .success(let tracks):
                let before = queue.nextId
                appendUnique(tracks)
                if queue.nextId == before { exhaustedAutoplaySeed = seed }
            // Failed, it may still move on to what that radio added, or offline to the downloads.
            case .failure(let error):
                autoplayRadioFailed(error)
            case nil:
                queueDownloadsOffline()
            }
            if queue.advance(user: true, repeat: repeatMode) != nil {
                startCurrent(blending: blending && jamWantsSound, playing: isPlaying || !wasPlaying)
            } else {
                stopAtQueueEnd()
            }
        }
    }

    /// `blending` for a song the user chose, `playing` false loads it paused, as a restart nobody asked for does while paused
    func startCurrent(blending: Bool = false, playing: Bool = true) {
        guard let track = queue.current.map({ withPickedVersion($0) }) else {
            stop()
            return
        }
        if castLink != nil {
            castStart(track, from: resumePosition(), playing: playing)
            return
        }
        if blending { wakeFromSleepFade() }
        // A guest still waiting to be let in plays their own songs, so choosing one undoes their pause too
        if blending, playing, jam != nil, jamGuest == nil { noteJamPause(false, user: true) }
        keepEpisodePosition()
        // Never between speeds, the outgoing item would take the incoming one's
        let blends = blending && !syncingJam && settings.value.fadeOnSkip && isAdvancing && track.id != current?.id && speed(for: track) == audio.speed
        // Only a local choice outranks resuming when a call ends
        if playing, jamGuest == nil { forgetInterruptionResume() }
        let recorded = playback.playRecorded == playback.generation
        playback.generation += 1
        // A song opened again or restored paused carries on without a second play
        let carryingPlay = playback.reopening(track.id) || playback.resume?.id == track.id
        if !playback.reopening(track.id) { playback.reopen = nil }
        if carryingPlay, recorded { playback.playRecorded = playback.generation }
        playback.started = false
        playback.loading = true
        playback.stalled = false
        playback.duration = track.seconds
        playback.requestedAt = .now
        playback.currentPremium = false
        // A skip to the song queued in the engine plays its stream, unless that is a Premium one being retried free.
        if gapless.queued?.trackID == track.id, playback.forceFree != track.id {
            gapless.unqueue(into: &prefetcher)
        } else {
            gapless.forget()
        }
        resolving?.cancel()
        queueing?.cancel()
        autoplay?.cancel()
        reopenWait?.cancel()
        sessionResume?.cancel()
        sessionResume = nil
        cancelPrefetchNext(keepingVersionFor: track.isVideo ? track.id : nil)
        // A restart or story restore may carry the same play on, whose first sound sends the update still owed
        if track.id == current?.id || carryingPlay { recorder.pauseNowPlaying() } else { recorder.cancelNowPlaying() }
        // Before the stop, which forgets how much of the song the engine holds.
        let held = heldStream(track.id)
        let ready = localStream(track.id) ?? held ?? prefetcher.take(track.id)
        if playback.duration <= 0, let length = ready?.stream.duration { playback.duration = length }
        // A guess went without asking Monochrome, which is asked now the song plays, the guess kept as YouTube's stream
        let guessed = guessedStream(ready)
        let prefetched = guessed == nil ? ready : nil
        // The output runs on while the stream resolves, so iOS keeps the app running, and the system's Now Playing,
        // through a slow fetch.
        if !blends || prefetched == nil { audio.stop(output: .changingSong) }
        playback.itemID = nil
        outgoing = nil
        resumeEpisode(track)
        present(track, at: resumePosition(), resolving: prefetched == nil, playing: playing && jamWantsSound, cancelPrefetch: false)
        updateBuffering()
        publishPlayback()
        // A stream resolved ahead needs no await, so the song loads on this turn and the quality badge never shows
        // empty in between.
        if let prefetched {
            load(track, prefetched, blending: blends)
            return
        }
        if stream != nil { stream = nil }

        let source = streamSource(for: track, youtube: guessed)
        let generation = playback.generation
        resolving = Task { [weak self] in
            async let resolved = Result { try await source() }
            // Wake the session and engine while the stream resolves, skipped offline so a failing song won't silence other apps
            if let self, isPlaying, downloads.online != false {
                let active = await activateAudioSession()?.value ?? true
                guard !Task.isCancelled, playback.generation == generation else { return }
                if active, isPlaying { audio.prepare() }
            }
            let result = await resolved
            guard let self, !Task.isCancelled, playback.generation == generation else { return }
            syncPremiumStatus()
            switch result {
            case .success(let prefetched): load(track, prefetched, tightenFallback: true)
            // Still offline, unless YouTube answered that it's gone for good
            case .failure(let error) where playback.reopening(track.id) && (error as? YTMError)?.kind != .unavailable: connectionLost()
            case .failure(let error):
                let song = await songVersion(ofRefused: track, error)
                guard !Task.isCancelled, playback.generation == generation else { return }
                if let song, queue.replace(where: { $0.id == track.id }, with: song) {
                    Logger.playback.info("\(track.id, privacy: .private): refused, playing its song version, \(song.id, privacy: .private)")
                    // The song stands in for a video picked by hand, so it's as much the listener's choice
                    if pickedId == track.id { pickedId = song.id }
                    startCurrent(playing: isPlaying)
                } else {
                    playbackFailed(track.title, sentence(for: error))
                }
            }
        }
    }

    private func load(_ track: Track, _ prefetched: StreamPrefetcher.Prefetched, blending: Bool = false, tightenFallback: Bool = false) {
        // Lossless went off or the song got a miss as it resolved; asked again, `usable` refuses the copy the same way
        if prefetched.stream.isLossless, !settings.value.lossless || Monochrome.misses(track.id) {
            prefetcher.remove(track.id)
            startCurrent(playing: isPlaying)
            return
        }
        show(prefetched.stream)
        do {
            let item = try audioItem(for: track, stream: prefetched.stream)
            // Only now, a rewire to or from 1x stops the output kept on while the stream resolves
            applySpeed()
            // Kept with when it was resolved, so previous, a jump back or repeat one plays it again without asking.
            prefetcher.storePlaying(track.id, prefetched)
            persistSoon()
            if tightenFallback, isPlaying, playback.reopen == nil { armAfterStart() }
            if isPlaying, let activating = activateAudioSession() {
                let generation = playback.generation
                resolving = Task { [weak self] in
                    _ = await activating.value
                    guard let self, !Task.isCancelled, playback.generation == generation else { return }
                    play(item, blending: blending)
                }
            } else {
                play(item, blending: blending)
            }
        } catch {
            // The old song was left sounding for the blend
            if blending { audio.stop(output: .changingSong) }
            playbackFailed(track.title, error.message)
        }
    }

    /// A load drops the engine's loop, so one kept through a reload of the same song goes again
    private func play(_ item: AudioItem, blending: Bool) {
        playback.itemID = item.id
        // With Automix on a skip echoes the old song out, as a DJ would, rather than crossfade it
        audio.play(item, from: resumePosition(), paused: !isPlaying, blending: blending, echoing: blending && settings.value.automix)
        if let loop { audio.setLoop(loop) }
    }

    private func resumePosition() -> Double {
        guard let resume = playback.resume, resume.id == queue.current?.id else { return 0 }
        return resume.position
    }

    /// A music video YouTube refused online gives way to its song, never a video so no swap leads back, nor kept as a pick
    private func songVersion(ofRefused video: Track, _ error: any Error) async -> Track? {
        guard jamGuest == nil else { return nil }
        guard video.isVideo, (error as? YTMError)?.kind == .unavailable, downloads.online != false, !isPickedVersion(video.id) else { return nil }
        // The lookup made ahead for this video may still be out, and its answer is the one wanted
        if versionLookupID == video.id { await versionLookup?.value }
        // Once each, as a lookup done is remembered, a song or none
        if songVersions.beginLookup(video.id) {
            let music = music
            let result = await Result { try await music.songVersion(of: video) }
            if case .success(let song) = result, !Task.isCancelled {
                songVersions.found(song, for: video.id)
                saveSongVersionsSoon()
            } else {
                songVersions.cancelLookup(video.id)
            }
        }
        return songVersion(for: video.id).flatMap { $0.isVideo ? nil : $0 }
    }

    /// Retries a few times, then stops so Play or the network's return carries on; a lossless copy's host that
    /// stopped answering while the phone is online gives way to YouTube's stream at once
    func connectionLost() {
        // Most likely the phone's own blip, so no rest at once, though three running do
        if downloads.online != false, losslessFailed(.cutOff) { return }
        if jamGuest != nil { return sitOutJamSong() }
        guard let id = queue.current?.id else { return }
        Logger.playback.warning("lost the connection")
        // Resolved afresh, as on Windows, which offline fails at once rather than riding out another minute.
        prefetcher.remove(id)
        if isPlayingStorySoundtrack {
            stop()
            return
        }
        if reopen(id, wait: { Self.reopenAfter * $0 }, maxTries: Self.maxReopens, trying: "Lost the connection; trying again",
                  gaveUp: "Lost the connection. Press play to carry on."), playback.carriedOn != id {
            carryOnWhenOnline()
        }
    }

    /// iOS may refuse the output after a call, not the song's fault so its stream is kept
    func outputFailed() {
        if jamGuest != nil { return sitOutJamSong() }
        guard let id = queue.current?.id else { return }
        Logger.playback.warning("the audio output couldn't start")
        reopen(id, wait: { _ in Self.reopenOutputAfter }, maxTries: Self.maxOutputReopens, trying: nil,
               gaveUp: "The audio output couldn't start. Press play to carry on.")
    }

    /// `wait` takes the try's number, true if it gave up while playing
    @discardableResult
    private func reopen(
        _ id: String, wait: (Int) -> Duration, maxTries: Int, trying: LocalizedStringResource?, gaveUp: LocalizedStringResource
    ) -> Bool {
        let tries = playback.reopenTry(id, position: currentTime)
        playback.started = false
        playback.heldPosition = resumePosition()
        guard isPlaying, tries <= maxTries else {
            let playing = isPlaying
            if tries > maxTries, !isPlayingStorySoundtrack { say(String(localized: gaveUp)) }
            stop()
            return playing
        }
        if tries == 1, let trying, !isPlayingStorySoundtrack { say(String(localized: trying)) }
        playback.loading = true
        playback.itemID = nil
        updateBuffering()
        publishPlayback()
        let generation = playback.generation
        reopenWait?.cancel()
        let due = ContinuousClock.now + wait(tries)
        reopenWait = Task { [weak self] in
            try? await Task.sleep(until: due)
            // A late event may have sent it after the song played on.
            guard let self, !Task.isCancelled, playback.generation == generation, !playback.started, playback.reopen != nil
            else { return }
            if !isPlaying {
                // Play then opens it.
                playback.loading = false
                updateBuffering()
            } else if due.overslept {
                stop()
            } else {
                startCurrent()
            }
        }
        return false
    }

    /// A lossless copy that failed is noted, so the song isn't asked for again while that lasts, and carries on from
    /// YouTube's stream where it got to, without a word; false when the song isn't playing one
    @discardableResult
    func losslessFailed(_ outcome: Monochrome.Outcome, fromCopy: Bool? = nil, counts: Bool = true) -> Bool {
        guard let id = queue.current?.id, let stream, stream.isLossless else { return false }
        Logger.playback.warning("\(id, privacy: .private): its lossless copy failed, playing YouTube's")
        Monochrome.note(outcome, for: id, counts: counts)
        prefetcher.remove(id)
        // The same song queued next, as on repeat one, mustn't hand the copy back as the restart unqueues it
        if let queued = gapless.queued, queued.trackID == id, queued.prefetched.stream.isLossless { gapless.queuedFailed = true }
        if fromCopy != nil { dropCopy(of: stream, id) }
        // Most likely the phone's own connection, so YouTube's stream failing to resolve too waits for it rather than skipping
        if jamGuest == nil, outcome == .cutOff || outcome == .stalled { playback.reopen = (id, 0) }
        restartCurrent()
        return true
    }

    /// The miss an engine failure of a lossless copy leaves: a link refused as it ran out, at `expiry`, a broken-off
    /// download that may go next time, a refusal before then among them as the host's own doing, anything else the file
    nonisolated static func losslessOutcome(of failure: AudioFailure?, expiry: Date?) -> Monochrome.Outcome {
        switch failure {
        case .refused: expiry.map { $0.timeIntervalSinceNow < 2 * 60 } == true ? .expired : .cutOff
        case .download, .storage: .cutOff
        case .notPublic: .notPublic
        default: .failedToPlay
        }
    }

    /// A Premium stream or a downloaded file retries once on the free stream without counting a second play, else the next song plays until a few in a row fail
    /// fromCopy, set when the engine failed to play a stream, drops its kept copy, and a copy that failed streams once
    func playbackFailed(_ title: String, _ message: String, fromCopy: Bool? = nil, failure: AudioFailure? = nil) {
        Logger.playback.warning("playback failed: \(message, privacy: .public)")
        if let id = queue.current?.id { prefetcher.remove(id) }
        if losslessFailed(Self.losslessOutcome(of: failure, expiry: stream?.losslessExpiry), fromCopy: fromCopy) { return }
        if let fromCopy, let id = queue.current?.id, let stream {
            dropCopy(of: stream, id)
            if fromCopy {
                Logger.playback.warning("\(id, privacy: .private): its kept copy failed to play, streaming it instead")
                restartCurrent()
                return
            }
        }
        if let id = queue.current?.id, playback.currentPremium || stream?.url.isFileURL == true, playback.forceFree != id {
            if playback.currentPremium {
                // Only a failed Premium stream implies other cached Premium URLs may be broken, not a damaged local file
                Task { [music] in await music.suspectPremiumPlayer() }
                prefetcher.clear()
            }
            playback.currentPremium = false
            playback.forceFree = id
            Logger.premium.info("\(id, privacy: .private): stream failed to play (\(message, privacy: .public)), retrying the free stream")
            restartCurrent()
            return
        }
        if jamGuest != nil { return sitOutJamSong() }
        playback.failures += 1
        // Moving on would start the next song, so Play tries this one again instead
        guard isPlaying else { return stopInPlace() }
        if isPlayingStorySoundtrack {
            // Temporary Replay soundtrack skips bad tracks silently and stops quietly once every candidate fails
            if playback.failures < queue.count, queue.peekNext(repeat: .all) != nil {
                next(user: true)
            } else {
                stop()
            }
            return
        }
        // Offline, YouTube Music skips songs with no copy on the phone without a word, through the whole queue.
        let offline = downloads.online == false
        // A Cast device can't play the phone's own files
        if offline, castLink == nil { return skipOffline() }
        if !offline { say(String(localized: "Couldn't play “\(title)”: \(message)")) }
        if playback.failures < (offline ? queue.count : Self.maxConsecutiveFailures), queue.peekNext(repeat: repeatMode) != nil {
            next(user: true)
        } else if offline {
            stopOffline()
        } else {
            stop()
        }
    }

    /// Straight to the next song on the phone or in the play cache, `failures` still bounds it, as that song may fail too
    private func skipOffline() {
        guard playback.failures < queue.count, let at = queue.currentIndex else { return stopOffline() }
        var ahead: [(entry: Int, id: String)] = []
        var seen = Set<String>()
        var found: Int?
        func inspect(_ slice: ArraySlice<Queue<Track>.Entry>) -> Bool {
            for entry in slice {
                let id = entry.item.id
                // As `withPickedVersion` will, which offline keeps the original only should it alone be on the phone
                let pick = versionPicks?.version(of: id)?.id ?? id
                if localStream(pick) != nil || (pick != id && localStream(id) != nil) {
                    found = entry.id
                    return true
                }
                if pick != playback.forceFree, seen.insert(pick).inserted {
                    ahead.append((entry.id, pick))
                }
            }
            return false
        }
        // As `nextIndex(user: true)`, which wraps unless repeat is off
        if !inspect(queue.entries[(at + 1)...]), repeatMode != .off {
            _ = inspect(queue.entries[..<at])
        }
        guard !ahead.isEmpty else { return land(on: found) }
        let (audio, generation, lossless) = (audio, playback.generation, settings.value.lossless)
        resolving = Task { [weak self, ahead, found] in
            let hit = await Self.firstCachedEntry(in: ahead, audio: audio, lossless: lossless) ?? found
            guard let self, !Task.isCancelled, playback.generation == generation else { return }
            land(on: hit)
        }
    }

    /// Not `jump(to:)`, which would forget the failures that bound the skip
    private func land(on entry: Int?) {
        guard let entry else { return stopOffline() }
        // Taken out meanwhile, so the queue is looked through again
        guard let index = queue.entries.firstIndex(where: { $0.id == entry }) else { return skipOffline() }
        queue.jump(to: index)
        flushPendingRadio()
        startCurrent(playing: isPlaying)
    }

    private func stopOffline() {
        stop()
        say(String(localized: "You're offline, and nothing else in the queue is downloaded."))
    }

    /// The system's media services restarted, taking the audio graph with them. The position is read first, as the
    /// rebuild stops the sound.
    func mediaServicesReset() {
        let position = currentTime
        audio.rebuild()
        if !isStopped { restartCurrent(from: position) }
    }

    /// Reloads the current song from where it got to, or `position`, without counting a second play; at the very
    /// end it starts over. Paused, it stays paused.
    func restartCurrent(from position: Double? = nil) {
        guard let id = queue.current?.id else { return }
        let position = position ?? currentTime
        let carryOn = playback.started && (playback.duration <= 0 || position < playback.duration - 1)
        // A retry that fails before it sounds still carries the play
        let recorded = playback.playRecorded == playback.generation
        let owed = playback.recordOnResume == playback.generation
        if carryOn { playback.resume = (id, position) }
        startCurrent(playing: isPlaying)
        if (carryOn && !owed) || recorded { playback.playRecorded = playback.generation }
    }

    /// Stops a paused song so that Play carries on the same play from here
    func stopInPlace() {
        if playback.started, let id = queue.current?.id {
            playback.resume = (id, currentTime)
            if playback.recordOnResume != playback.generation { playback.playRecorded = playback.generation }
        }
        stop()
    }

    /// Stops the sound, keeping the song shown where it got to.
    func stop() {
        keepEpisodePosition()
        playback.heldPosition = currentTime
        playback.started = false
        playback.loading = false
        playback.itemID = nil
        resolving?.cancel()
        reopenWait?.cancel()
        sessionResume?.cancel()
        sessionResume = nil
        cancelAfterStart()
        cancelPrefetchNext()
        cancelPrefetchLyrics()
        cancelStaleSegmentFetches(keepPlayback: false)
        prefetcher.cancelPending(except: prefetcher.guess)
        gapless.sung.keep([])
        markersLoad?.cancel()
        markersLoad = nil
        if markers == nil { markersFor = nil }
        deferredMarkers = nil
        nowPlaying?.cancelMotion()
        // A dropped or refused song carries on as the same play
        let reopening = queue.current.map { playback.reopening($0.id) } ?? false
        if reopening { recorder.pauseNowPlaying() } else { recorder.cancelNowPlaying() }
        queueing?.cancel()
        gapless.unqueue(into: &prefetcher)
        // A radio or the Jam host may still have the next song on its way
        audio.stop(output: playback.skipWaits != nil || jam != nil ? .waitingForMusic : .drain)
        markAudioRouteStale()
        if isPlaying { isPlaying = false }
        recorder.flushWatch(reopening ? .now : .last, paused: true, reporting: reportsToYouTube, onScreen: downloads.lyrics.onScreen)
        updateBuffering()
        publishPlayback()
        persistSoon()
    }
}
