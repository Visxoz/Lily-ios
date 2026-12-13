import Foundation

/// Plans the fade into the next item, and hands Automix's windows to the beat model
extension PlaybackEngine {
    /// Seconds to spare past the tail's analysis before a blend waits no longer for the beat model
    private static let beatWaitSeconds = 3.0
    /// Song seconds Automix's reach adds so the next item is asked of the beat model early enough to answer in time
    static let beatModelSeconds = 10.0

    /// Nil goes back to the onsets alone and frees the model
    func useBeatModel(_ url: URL?) {
        beatPrepareTask?.cancel()
        beatPrepareTask = nil
        let tracker = url.map(BeatTracker.init)
        beatTracker = tracker
        let canRefresh = plan.map { $0.from.position < $0.start } ?? true
        if canRefresh {
            for track in [producing, next].compactMap(\.self) {
                track.resetBeats(modelling: tracker != nil)
            }
        }
        guard let tracker else { return }
        // Detached so warm-up never retains the engine actor; keep tracker so transient load failures can retry
        beatPrepareTask = Task.detached(priority: .utility) { await tracker.prepare() }
        if canRefresh, plan != nil, nextTransition == .automix, replan() {
            fill()
        }
    }

    /// Refreshes where the two songs are sung and replans an unstarted Automix blend with the new spans
    func updateNextSung(_ sung: Sung, session: UInt64) {
        guard session == self.session, sung != nextSung else { return }
        nextSung = sung
        if nextTransition == .automix, replan() {
            fill()
        }
    }

    /// Cuts at most `silenceTrimSeconds` of trailing silence so the blend ends where the music does, waiting for a
    /// last blend's deck to drain as its decoder is ahead
    func planFade() {
        guard plan == nil, let next, next.leadTrimmed, let track = producing, track.deck == nil,
              let rate = track.sampleRate, let nextRate = next.nativeRate, next.canMatchRate(rate),
              let songLength = track.length else { return }
        let limit = Self.trimFrames(rate)
        let (start, length, style, decks): (Int64, Int64, Automix.Style, Automix.Decks?)
        switch nextTransition {
        case .gapless:
            return
        case .crossfade(let seconds, let curve):
            guard let found = track.soundEnd(limit: limit) else { return }
            // What is scheduled already plays as it is, so a late plan shortens the fade
            let from = max(found - Int64(seconds * rate), track.position)
            (start, length, style, decks) = (from, max(found - from, 0), .fade(curve), nil)
        case .automix:
            // The model is waited for only while a blend could still start well after its answer
            let spare = Double(songLength - limit - track.position) / rate
            let tracker = spare > Automix.tailSeconds + Self.beatWaitSeconds ? beatTracker : nil
            let outRate = track.nativeRate ?? rate
            // Both asked before either is waited for, each at its own native rate so cached analyses stay native
            let ending = track.tail(limit: Self.trimFrames(outRate), frames: Int64(Automix.tailSeconds * outRate), modelling: tracker != nil)
            let opening = next.intro(frames: Int64(Automix.introSeconds * nextRate), modelling: tracker != nil)
            if let tracker {
                askBeats(track, tracker)
                askBeats(next, tracker)
            }
            guard let opening, let (nativeEnd, nativeTail) = ending else { return }
            let found = track.outputFrames(nativeEnd)
            let tail = outRate == rate ? nativeTail : nativeTail.scaled(by: rate / outRate)
            let intro = nextRate == rate ? opening : opening.scaled(by: rate / nextRate)
            let introRate = next.sampleRate ?? nextRate
            let voices = Automix.Voices(
                nextSung, tail: tail, intro: intro, tailEnd: Double(found) / rate, introStart: Double(next.position) / introRate, rate: rate
            )
            // Within what is yet to be scheduled, so the beats still land together
            let mix = Automix.plan(tail: tail, intro: intro, rate: rate, room: Int(max(found - track.position, 0)), voices: voices)
            // The tail's frames counted from the item's
            (start, length, style, decks) = (found - Int64(tail.frames) + Int64(mix.start), Int64(mix.frames), mix.style, mix.decks)
        }
        plan = FadePlan(
            from: track, start: start, length: length, mixer: Automix.Mixer(frames: Int(length), style: style, rate: rate),
            decks: decks
        )
    }

    /// Replans while what is scheduled still stops short of the blend's start, keeping the old plan if none is made
    private func replan() -> Bool {
        guard let old = plan, old.from.position < old.start else { return false }
        plan = nil
        planFade()
        if plan == nil { plan = old }
        return true
    }

    /// Each window's answer, even a failure, makes its analysis unless the track is gone, and the blend is planned
    /// with it
    private func askBeats(_ track: Track, _ tracker: any BeatTracking) {
        for (window, mel) in track.takeMels() {
            track.beatTasks.append(Task { [self] in
                let answer: (seed: Automix.Seed?, modelled: Bool)
                do {
                    answer = (try await tracker.seed(mel), true)
                } catch {
                    answer = (nil, false)
                }
                // A prediction under way still answers after its track is gone or `resetBeats` asked afresh
                guard !Task.isCancelled else { return }
                let seeded = track.answered(window, seed: answer.seed, modelled: answer.modelled)
                guard track === producing || track === next else { return }
                // A plan made on the onsets is made again with the beats while what is scheduled stops short of its
                // start, the old one kept should none be made
                if seeded, window == (track === producing ? .tail : .intro) {
                    _ = replan()
                }
                fill()
            })
        }
    }
}
