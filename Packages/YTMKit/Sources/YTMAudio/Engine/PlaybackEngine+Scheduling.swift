import AVFoundation
import os

extension PlaybackEngine {
    /// Allow for a short last buffer or a late callback, without sending a burst after a stall
    struct Progress {
        var next = ContinuousClock.now + AudioPlayer.progressInterval
        let send: @Sendable (UInt64, String) -> Void

        mutating func rendered(session: UInt64, id: String, at now: ContinuousClock.Instant = .now) {
            let slack = Duration.milliseconds(200)
            guard now + slack >= next else { return }
            next = max(next, now - slack) + AudioPlayer.progressInterval
            send(session, id)
        }
    }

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
            var limit = frames(Self.bufferSeconds)
            if let loop, let rate = track.sampleRate {
                let left = Int64((loop.upperBound * rate).rounded()) - track.position
                if left <= 0 || track.finished {
                    // A download that died in the loop ends it so the failure's reported, not lapped over forever
                    guard track.failure == nil || !track.finished else { return nil }
                    // Nothing past the start ever plays, so it ends as usual rather than spinning here
                    guard track.position > Int64((loop.lowerBound * rate).rounded()) || !track.finished else {
                        self.loop = nil
                        loopTail = nil
                        emit(.loopDropped(loop))
                        continue
                    }
                    // Past the end with no tail begun, a seek overshot it so the restart fades in instead, a begun one waited on the file
                    if left == 0 || track.finished || loopTail?.jumped == false {
                        guard decodeTail(track) else { return nil }
                    }
                    track.seek(to: loop.lowerBound)
                    // Nothing's queued to pin the clock back, so the time doesn't run on past the end for a buffer
                    if track === heard, scheduled.isEmpty { clock.pin(loop.lowerBound, since: nil) }
                    loopTail?.jumped = true
                    continue
                }
                limit = min(limit, Int(left))
            } else {
                // Buffer some sound before scanning or upgrading a window.
                if plan == nil, next != nil, nextTransition != .gapless,
                   nextTransition != .automix || aheadFrames >= frames(Self.aheadSeconds - Self.bufferSeconds)
                    || track.length.map({ $0 - track.position <= Int64(frames(Self.aheadSeconds)) }) == true
                    || readyForAutomix(track) {
                    planFade()
                }
                if let plan, plan.from === track {
                    // As it is up to the fade, so any deck joins it there
                    let left = plan.start - track.position
                    guard left > 0 else {
                        beginFade(plan)
                        continue
                    }
                    limit = min(limit, Int(left))
                }
            }
            if let made = decodedBuffer(track, frames: limit) {
                return made
            }
            guard track.finished, loop != nil || followOn() else { return nil }
        }
        return nil
    }

    private func readyForAutomix(_ track: Track) -> Bool {
        guard let next, track.analyses.tail != nil, next.analyses.intro != nil else { return false }
        if modelBudget(track) == .none { return true }
        let detail = musicDetail
        return track.models(for: .tail, tracker: beatTracker != nil, reader: detail) == (false, false)
            && next.models(for: .intro, tracker: beatTracker != nil, reader: detail) == (false, false)
    }

    private func decodedBuffer(_ track: Track, frames limit: Int) -> (AVAudioPCMBuffer, Scheduled)? {
        guard case .frames = track.supply(), let (buffer, out) = acquireBuffer(track, frames: limit) else { return nil }
        let first = track.position
        let filled = decode(track, into: out, from: 0, to: limit)
        guard filled > 0 else {
            recycleBuffer(buffer)
            return nil
        }
        if let tail = loopTail, tail.jumped, let held = tail.buffer.floatChannelData {
            let length = frames(Self.fadeInSeconds)
            let count = min(filled, length - tail.faded)
            Crossfade.fadeUnder(
                (UnsafePointer(held[0]), UnsafePointer(held[1])), frames: Int(tail.buffer.frameLength), into: out, count: count, over: length, at: tail.faded
            )
            loopTail?.faded += count
            if tail.faded + count >= length { loopTail = nil }
        }
        buffer.frameLength = AVAudioFrameCount(filled)
        return (buffer, Scheduled(track: track, buffer: buffer, first: first, frames: filled, song: track.position - first))
    }

    /// Copies frames at the track's gain into `out` from frame `start` until `limit` or a pause in its supply,
    /// returning where it got to
    private func decode(_ track: Track, into out: UnsafePointer<UnsafeMutablePointer<Float>>, from start: Int, to limit: Int) -> Int {
        let gain = gainRamp(track, frames: limit)
        var filled = start
        while filled < limit, case .frames(let count) = track.supply(), let channels = track.channels {
            let taken = min(count, limit - filled)
            Crossfade.copy(channels, gain: gain, count: taken, into: out, at: filled)
            track.consume(taken)
            filled += taken
        }
        track.gain = gain.at(filled)
        return filled
    }

    /// The fade's length of what follows the loop's end, so the jump back fades it out rather than clicking, false
    /// while it waits on the file, silence once the item's ended
    private func decodeTail(_ track: Track) -> Bool {
        let length = frames(Self.fadeInSeconds)
        if loopTail == nil {
            // Without room for one, it jumps unfaded
            guard let (buffer, _) = Self.makeBuffer(track, frames: length) else { return true }
            loopTail = LoopTail(buffer: buffer)
        }
        guard let tail = loopTail?.buffer, let out = tail.floatChannelData else { return true }
        let filled = decode(track, into: UnsafePointer(out), from: Int(tail.frameLength), to: length)
        tail.frameLength = AVAudioFrameCount(filled)
        return filled == length || track.finished
    }

    /// Counts as the incoming item's buffer: the switch is heard as the fade starts.
    private func mixedBuffer(_ track: Track, under fade: Fade) -> (AVAudioPCMBuffer, Scheduled)? {
        // A skip joins on its first buffer, so an echo's is no longer than a crossfade's and joins as soon
        let count = min(frames(skippedFrom == nil ? Self.bufferSeconds : Self.skipBlendSeconds), Int(fade.remaining))
        guard track.supply() != .waiting, let (buffer, out) = acquireBuffer(track, frames: count) else { return nil }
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
        guard filled > 0 else {
            recycleBuffer(buffer)
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(filled)
        return (buffer, Scheduled(track: track, buffer: buffer, first: first, frames: filled, song: track.position - first))
    }

    /// The most a quiet track is turned up, +6 dB, as its peaks are unknown and quiet tracks are often the
    /// dynamic ones, the sound unit's lookahead limiter catches the rest
    static let maxBoost: Float = 1.995_262_3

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

    private func acquireBuffer(_ track: Track, frames: Int) -> (AVAudioPCMBuffer, UnsafePointer<UnsafeMutablePointer<Float>>)? {
        guard let format = track.bufferFormat else { return nil }
        if let last = bufferPool.last, last.format != format {
            bufferPool.removeAll()
        }
        if let index = bufferPool.indices.reversed().first(where: { Int(bufferPool[$0].frameCapacity) >= frames }) {
            let reused = bufferPool.remove(at: index)
            if let out = reused.floatChannelData {
                return (reused, UnsafePointer(out))
            }
        }
        return Self.makeBuffer(track, frames: frames)
    }

    private func recycleBuffer(_ buffer: AVAudioPCMBuffer) {
        guard bufferPool.count < Self.maxPooledBuffers,
              let format = graph.playerFormat, buffer.format == format,
              Int(buffer.frameCapacity) >= Int(Self.bufferSeconds * format.sampleRate) else { return }
        bufferPool.append(buffer)
    }

    private static func makeBuffer(_ track: Track, frames: Int) -> (AVAudioPCMBuffer, UnsafePointer<UnsafeMutablePointer<Float>>)? {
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
        var (length, mixer, made) = (plan.length, plan.mixer, plan.made)
        if length > 0, let decks = plan.decks {
            // Both or neither so the beats never meet halfway, deferring a short crossfade if a deck fails
            if let outgoing = Stretch.Reader(curve: decks.outgoing, from: plan.from.position, rate: rate),
               let into = Stretch.Reader(curve: decks.incoming, from: incoming.position, rate: rate) {
                plan.from.deck = outgoing
                incoming.deck = into
            } else {
                let remaining = Int64(decks.outgoing.songFrames(Double(length)).rounded())
                let short = min(remaining, Int64(0.5 * rate))
                let fallback = Automix.Mixer(frames: Int(short), style: .crossfade, rate: rate)
                let deferred = plan.start + remaining - short
                made?.style = .crossfade
                made?.blend.crossfade(from: max(deferred, plan.from.position), frames: short)
                if plan.from.position < deferred {
                    // Drop the pre-matched resampler so a seek or startAfresh before `deferred` keeps native rate
                    incoming.resetRate()
                    self.plan = FadePlan(
                        from: plan.from, start: deferred, length: short, mixer: fallback, decks: nil, made: made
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
            incoming.mixedIn = made?.blend
        }
        guard let made else { return }
        let seconds = Double(length) / rate
        Logger.automix.debug(
            """
            \(Self.caseName(made.style), privacy: .public), synced \(made.blend.synced), \(seconds, format: .fixed(precision: 1)) s, \
            beats \(Self.caseName(made.tail), privacy: .public) into \(Self.caseName(made.intro), privacy: .public), \
            planned \(made.left, format: .fixed(precision: 1)) s before the end
            """
        )
    }

    /// A case's name alone for the log, whatever cases the planner has, "none" for nil
    private static func caseName(_ value: Any?) -> String {
        value.map { String(String(describing: $0).prefix { $0 != "(" }) } ?? "none"
    }

    private func followOn() -> Bool {
        guard let next, let track = producing, track.failure == nil, next.sampleRate == track.sampleRate, isReady(next) else { return false }
        producing = next
        self.next = nil
        plan = nil
        // Automix wanted a blend and none was planned in time, which the log would otherwise never show
        if nextTransition == .automix { Logger.automix.debug("no blend, joined as it is") }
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
        recycleBuffer(done.buffer)
        aheadFrames -= done.frames
        if done.track.mixedIn?.isOver(by: done.first + done.song) == true { done.track.mixedIn = nil }
        // Paused, the player still runs silently till its stop; reset only if the schedule ran dry.
        guard !paused else {
            if scheduled.isEmpty, playerRunning {
                resetPlayer()
                clock.hold()
            }
            return
        }
        if let following = scheduled.first, following.track !== done.track {
            crossed(into: following.track, first: following.first)
        }
        pinClock()
        if heard === done.track { progress?.rendered(session: session, id: done.track.item.id) }
        fill()
    }

    func crossed(into track: Track, first: Int64) {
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
            ended(track)
        } else if playerRunning {
            resetPlayer()
            clock.hold()
        }
    }

    /// The item has played out; a next that could not follow on (another rate, or still opening) starts afresh.
    private func ended(_ track: Track) {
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
        failure == .dropped ? .dropped(id: track.item.id) : .failed(id: track.item.id, failure: failure, fromCopy: track.loader.playsCopy)
    }

    /// A silent item's failure may go unanswered by the player, so the output still sleeps after it.
    func finish() {
        guard let track = producing ?? heard else { return }
        heard = nil
        producing = nil
        resetPlayer()
        if track.hasSounded {
            emit(.finished)
            // Keep output alive for the caller's next play() or stop(), while still sleeping if `.finished` goes unanswered
            stopOutputWhenIdle(after: finishGrace)
        } else {
            emit(.failed(id: track.item.id, failure: .silent, fromCopy: track.loader.playsCopy))
            stopOutputWhenIdle()
        }
    }

    /// Starts the item on a fresh player timeline, as one of another rate must.
    func startAfresh(_ track: Track) {
        if nextTransition == .automix { Logger.automix.debug("no blend, started afresh") }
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

    /// Restarts on the next buffer, made before the stop so it's back to back, false with none ready
    func joinPlayer() -> Bool {
        guard let (buffer, entry) = nextBuffer() else { return false }
        // At 1x nothing is held, and the reverb's tail rings on
        resetPlayer(joining: true)
        schedule(buffer, entry)
        return true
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
        // Its jump goes with the queue, the restart fading in instead
        loopTail = nil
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
        guard let heard, let rate = heard.sampleRate, let run = queuedRun(of: heard) else { return }
        let start = Double(run.first) / rate
        let end = Double(run.end) / rate
        guard let (seconds, hostTime, pace) = sounding(heard) else {
            let current = clock.position()
            clock.pin(current > end + 1 ? start : min(current, end), since: nil)
            return
        }
        clock.pin(seconds, since: hostTime, limit: end, pace: pace)
    }

    /// The item frames `track`'s queued sound covers up to any loop's jump back, `whole` with none after
    func queuedRun(of track: Track) -> (first: Int64, end: Int64, whole: Bool)? {
        var run: (first: Int64, end: Int64, whole: Bool)?
        for entry in scheduled where entry.track === track {
            guard let found = run else {
                run = (entry.first, entry.first + entry.song, true)
                continue
            }
            if entry.first < found.end {
                run?.whole = false
                break
            }
            run?.end = entry.first + entry.song
        }
        return run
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
