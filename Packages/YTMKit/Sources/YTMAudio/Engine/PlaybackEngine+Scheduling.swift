import AVFoundation

extension PlaybackEngine {
    func fill() {
        guard settleSkip() else { return }
        // Paused with the output stopped, `resume` remakes the schedule, so one buffer announces the start
        let target = paused && !graph.engine.isRunning ? 1 : frames(Self.aheadSeconds)
        while aheadFrames < target, let (buffer, entry) = nextBuffer() {
            schedule(buffer, entry)
        }
        if scheduled.isEmpty {
            drained()
        }
        updateBuffering()
    }

    private func frames(_ seconds: Double) -> Int {
        Int(seconds * (producing?.sampleRate ?? 48_000))
    }

    func nextBuffer() -> (AVAudioPCMBuffer, Scheduled)? {
        while let track = producing, track.decoder != nil {
            guard trimSilence(track) else { return nil }
            if let fade {
                return mixedBuffer(track, under: fade)
            }
            // Automix analyses for long enough to hold up a first sound, so ones not yet kept wait for a cushion unless the track is nearly over
            let analysed = track.analyses.tail != nil && next?.analyses.intro != nil
            let nearEnd = track.length.map { $0 - track.position <= Int64(frames(Self.aheadSeconds)) } == true
            if nextTransition != .automix || analysed || nearEnd || aheadFrames >= frames(Self.aheadSeconds - Self.bufferSeconds) {
                planFade()
            }
            var limit = frames(Self.bufferSeconds)
            if let plan, plan.from === track {
                // As it is up to the fade, so any deck joins it there
                let left = plan.start - track.position
                guard left > 0 else {
                    beginFade(plan)
                    continue
                }
                limit = min(limit, Int(left))
            }
            if let made = decodedBuffer(track, frames: limit) {
                return made
            }
            guard track.finished, followOn() else { return nil }
        }
        return nil
    }

    private func decodedBuffer(_ track: Track, frames limit: Int) -> (AVAudioPCMBuffer, Scheduled)? {
        guard case .frames = track.supply(), let (buffer, out) = Self.buffer(track, frames: limit) else { return nil }
        let first = track.position
        let gain = gainRamp(track, frames: limit)
        var filled = 0
        while filled < limit, case .frames(let count) = track.supply(), let channels = track.channels {
            let taken = min(count, limit - filled)
            Crossfade.copy(channels, gain: gain, count: taken, into: out, at: filled)
            track.consume(taken)
            filled += taken
        }
        track.gain = gain.at(filled)
        guard filled > 0 else { return nil }
        buffer.frameLength = AVAudioFrameCount(filled)
        return (buffer, Scheduled(track: track, first: first, frames: filled, song: track.position - first))
    }

    /// Counts as the incoming item's buffer: the switch is heard as the fade starts.
    private func mixedBuffer(_ track: Track, under fade: Fade) -> (AVAudioPCMBuffer, Scheduled)? {
        let count = min(frames(Self.bufferSeconds), Int(fade.remaining))
        guard track.supply() != .waiting, let (buffer, out) = Self.buffer(track, frames: count) else { return nil }
        let first = track.position
        let gains = (incoming: gainRamp(track, frames: count), outgoing: gainRamp(fade.from, frames: count))
        var filled = 0
        while filled < count {
            let incoming = track.supply()
            if incoming == .waiting {
                break
            }
            let outgoing = fade.from.supply()
            // The outgoing item has fallen behind its download, so the fade waits for it too.
            if outgoing == .waiting {
                break
            }
            // Either side may have ended, and is silence from there.
            let taken = min(Self.frames(in: incoming), Self.frames(in: outgoing), count - filled)
            fade.mixer.mix(
                incoming: incoming == .ended ? nil : track.channels,
                outgoing: outgoing == .ended ? nil : fade.from.channels,
                gains: gains,
                count: taken,
                at: Int(fade.mixed) + filled,
                into: out,
                offset: filled
            )
            if incoming != .ended {
                track.consume(taken)
            }
            if outgoing != .ended {
                fade.from.consume(taken)
            }
            filled += taken
        }
        track.gain = gains.incoming.at(filled)
        fade.from.gain = gains.outgoing.at(filled)
        self.fade?.mixed += Int64(filled)
        if let fade = self.fade, fade.remaining <= 0 {
            self.fade = nil
            track.leaveDeck()
        }
        guard filled > 0 else { return nil }
        buffer.frameLength = AVAudioFrameCount(filled)
        return (buffer, Scheduled(track: track, first: first, frames: filled, song: track.position - first))
    }

    /// The most a quiet track is turned up, +3 dB, as its peaks are unknown and quiet tracks are often the
    /// dynamic ones; the sound unit's limiter catches the rest.
    static let maxBoost: Float = 1.412_537_5

    /// The gain played for a track whose loudness correction is `gain`. The cap comes after the level, so Quiet
    /// turns up as far as Normal does.
    static func normalised(_ gain: Float, by level: Float?) -> Float {
        level.map { min(gain * $0, maxBoost) } ?? 1
    }

    /// Ramps from where the last buffer ended, so a change of normalisation reaches the item playing without a click.
    private func gainRamp(_ track: Track, frames: Int) -> Crossfade.Ramp {
        let gain = Self.normalised(track.loudnessGain, by: normalise)
        return Crossfade.Ramp(from: track.gain ?? gain, to: gain, length: frames)
    }

    private static func frames(in supply: PacketDecoder.Supply) -> Int {
        if case .frames(let count) = supply { count } else { .max }
    }

    private static func buffer(_ track: Track, frames: Int) -> (AVAudioPCMBuffer, UnsafePointer<UnsafeMutablePointer<Float>>)? {
        guard frames > 0, let format = track.bufferFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let out = buffer.floatChannelData else { return nil }
        return (buffer, UnsafePointer(out))
    }

    private func beginFade(_ plan: FadePlan) {
        self.plan = nil
        guard let incoming = next, let rate = plan.from.sampleRate else { return }
        if incoming.sampleRate != rate, !incoming.matchRate(rate) {
            return
        }
        var (length, mixer) = (plan.length, plan.mixer)
        if length > 0, let decks = plan.decks {
            // Both or neither so the beats never meet halfway, deferring a short crossfade if a deck fails
            if let outgoing = Stretch.Reader(curve: decks.outgoing, from: plan.from.position, rate: rate),
               let into = Stretch.Reader(curve: decks.incoming, from: incoming.position, rate: rate) {
                plan.from.startDeck(outgoing)
                incoming.startDeck(into)
            } else {
                let short = min(length, Int64(0.5 * rate))
                let fallback = Automix.Mixer(frames: Int(short), style: .crossfade, rate: rate)
                let deferred = plan.start + length - short
                if plan.from.position < deferred {
                    // Drop the pre-matched resampler so a seek or startAfresh before `deferred` keeps native rate
                    incoming.resetRate()
                    self.plan = FadePlan(
                        from: plan.from, start: deferred, length: short, mixer: fallback, decks: nil
                    )
                    return
                }
                (length, mixer) = (short, fallback)
            }
        }
        producing = incoming
        next = nil
        if length > 0 {
            fade = Fade(from: plan.from, length: length, mixer: mixer)
        }
    }

    private func followOn() -> Bool {
        guard let next, let track = producing, track.failure == nil, next.sampleRate == track.sampleRate, isReady(next) else { return false }
        producing = next
        self.next = nil
        plan = nil
        return true
    }

    func schedule(_ buffer: AVAudioPCMBuffer, _ entry: Scheduled) {
        var entry = entry
        if scheduled.isEmpty, graph.playerFormat != buffer.format {
            resetPlayer()
            guard graph.connectPlayer(buffer.format) else {
                outputFailed()
                return
            }
        }
        if let fadeIn = fadeInNext, let out = buffer.floatChannelData {
            Crossfade.fadeIn(out, count: entry.frames, over: Int(fadeIn * buffer.format.sampleRate))
            fadeInNext = nil
        }
        // The player ran dry before this buffer, so it starts the next item at once.
        let didCross = scheduled.isEmpty && heard != nil && entry.track !== heard
        if didCross {
            crossed(into: entry.track, first: entry.first)
        }
        entry.start = playerFrames
        playerFrames += Int64(entry.frames)
        aheadFrames += entry.frames
        scheduled.append(entry)
        let generation = generation
        graph.player.scheduleBuffer(buffer, completionCallbackType: .dataRendered) { [weak self] _ in
            self?.send { $0.rendered(generation) }
        }
        if !playerRunning, !paused {
            startPlayer()
            // The output refused, so the track never sounded
            guard playerRunning else { return }
        } else if didCross, playerRunning, !paused {
            // Re-anchor the clock immediately when crossing while the player stayed running
            pinClock()
        }
        if !entry.track.hasSounded {
            entry.track.hasSounded = true
            if entry.track.announcesStart {
                emit(.started(id: entry.track.item.id))
            }
        }
    }

    func rendered(_ generation: Int) {
        guard generation == self.generation, !scheduled.isEmpty else { return }
        let done = scheduled.removeFirst()
        aheadFrames -= done.frames
        if let following = scheduled.first, following.track !== done.track {
            crossed(into: following.track, first: following.first)
        }
        pinClock()
        fill()
    }

    private func crossed(into track: Track, first: Int64) {
        heard = track
        if let rate = track.sampleRate {
            clock.pin(Double(first) / rate, since: nil)
        }
        describeHeard()
        emit(.advanced(id: track.item.id))
    }

    /// Nothing is scheduled: the item heard has ended, or the download has fallen behind.
    private func drained() {
        guard let track = producing else { return }
        if track.finished, fade == nil {
            ended()
        } else if playerRunning {
            resetPlayer()
            clock.hold()
        }
    }

    /// The item has played out; a next that could not follow on (another rate, or still opening) starts afresh.
    private func ended() {
        guard let track = producing else { return }
        if let failure = track.failure {
            next?.cancel()
            next = nil
            // Its download stops, so what failed is never kept after the player drops its copy
            track.cancel()
            emit(Self.event(track, failure))
            // A next that failed before a sound of it was heard leaves the item heard to end as usual.
            if let heard, heard !== track {
                producing = heard
                finish()
                return
            }
            heard = nil
            producing = nil
            resetPlayer()
            // Should the player not answer the failure, the output still sleeps.
            stopOutputWhenIdle()
        } else if let next {
            if isReady(next) {
                startAfresh(next)
            } else {
                awaitingNext = true
            }
        } else {
            finish()
        }
    }

    /// An item's failure, as a dropped connection when its download says so.
    static func event(_ track: Track, _ failure: AudioFailure) -> AudioEvent {
        failure == .dropped ? .dropped(id: track.item.id) : .failed(id: track.item.id, message: failure.message, fromCopy: track.loader.playsCopy)
    }

    /// A silent item's failure may go unanswered by the player, so the output still sleeps after it.
    func finish() {
        guard let track = producing ?? heard else { return }
        heard = nil
        producing = nil
        resetPlayer()
        if track.hasSounded {
            emit(.finished)
        } else {
            emit(.failed(id: track.item.id, message: AudioFailure.silent.message, fromCopy: track.loader.playsCopy))
            stopOutputWhenIdle()
        }
    }

    /// Starts the item on a fresh player timeline, as one of another rate must.
    func startAfresh(_ track: Track) {
        heard?.cancel()
        track.resetRate()
        heard = track
        producing = track
        next = nil
        plan = nil
        awaitingNext = false
        if let rate = track.sampleRate {
            clock.pin(Double(track.position) / rate, since: nil)
        }
        describeHeard()
        emit(.advanced(id: track.item.id))
        restartPlayer()
    }

    // MARK: The player

    func restartPlayer(dropping: Bool = false) {
        resetPlayer(dropping: dropping)
        fill()
    }

    /// `dropping` cuts held sound and the reverb's tail, `joining` resets no sound and fades in briefly
    func resetPlayer(dropping: Bool = false, joining: Bool = false) {
        generation += 1
        graph.player.stop()
        scheduled.removeAll()
        aheadFrames = 0
        playerFrames = 0
        playerRunning = false
        fadeInNext = joining ? Self.joinFadeInSeconds : Self.fadeInSeconds
        if !joining { graph.resetSound(dropping: dropping) }
        // Nothing left to blend out of
        skippedFrom?.cancel()
        skippedFrom = nil
    }

    func startPlayer() {
        guard graph.start(), graph.play() else {
            outputFailed()
            return
        }
        playerRunning = true
        clock.run()
    }

    private func outputFailed() {
        let failed = heard ?? producing
        clear()
        if let failed {
            emit(.outputFailed(id: failed.item.id))
        }
    }

    /// Pins the clock to `heard`'s audible frame, the rendered one less what the time-pitch holds
    func pinClock() {
        guard let heard, let rate = heard.sampleRate,
              let first = scheduled.first(where: { $0.track === heard }),
              let last = scheduled.last(where: { $0.track === heard }) else { return }
        let start = Double(first.first) / rate
        let end = Double(last.first + last.song) / rate
        guard let (seconds, hostTime, pace) = sounding(heard) else {
            let current = clock.position()
            clock.pin(current > end + 1 ? start : min(current, end), since: nil)
            return
        }
        clock.pin(seconds, since: hostTime, limit: end, pace: pace)
    }

    /// `track`'s second at the last render's host time, and its song seconds per second
    func sounding(_ track: Track) -> (seconds: Double, hostTime: UInt64?, pace: Double)? {
        guard playerRunning, let rate = track.sampleRate, let (sample, hostTime) = graph.renderedSample(),
              let entry = scheduled.first(where: { $0.track === track && sample < $0.start + Int64($0.frames) }) else { return nil }
        let pace = Double(entry.song) / Double(entry.frames)
        let frame = Double(entry.first) + Double(max(sample - entry.start, 0)) * pace
        return (max(frame / rate - graph.held * pace, 0), hostTime, pace)
    }

    func updateBuffering() {
        let waiting = !paused && (producing != nil || awaitingNext) && scheduled.isEmpty
        if waiting != buffering {
            buffering = waiting
            emit(.buffering(waiting))
        }
    }
}
