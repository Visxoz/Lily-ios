import Foundation

/// Hands a pair over where no blend on one clock is found: echoed out, dropped on the one, else faded, blended or swept
extension Automix {
    /// How far under its loud level a tail is clearly on its way out, in dB, where a drop takes a fade-out over
    private static let recedingDB = 9.0
    /// Cue ticks a sung opening comes up over, so its first word is heard
    private static let pickupTicks = 3.0
    /// An unsynced blend's aim where the outgoing neither fades nor the incoming builds, in seconds
    static let blendSeconds = 8.0

    /// The outgoing's hard end echoed out, else the incoming dropped on its beat, else a blend over its fade-out or
    /// the incoming's build within `longest` frames, short or swept where the two voices come close
    static func handover(
        tail: Analysis, intro: Analysis, rate: Double, voices: Voices, heard: Harmony, longest: Double, gainRatio: Float
    ) -> Mix {
        let shortest = min(minSeconds * rate, longest)
        let sung = voices.longest(rate: rate) ?? .infinity
        let after = voices.quietTail ?? .infinity
        let before = voices.firstSung ?? .infinity
        let (length, style): (Double, Style)
        if !voices.pickup, let (found, beat) = tail.echo(longest: min(longest, sung, after), rate: rate) {
            (length, style) = (found, .echo(beat: Int(beat.rounded())))
        } else if let dropped = drop(tail: tail, intro: intro, rate: rate, voices: voices, heard: heard, longest: longest) {
            return dropped
        } else if voices.pickup || (after.isFinite && sung < shortest && min(after, before) < shortest * Double(1 - skew)) {
            // An equal-power fade reaches half gain one third of the way in. Keep the first sung tick audible.
            let opening = voices.pickup ? pickupTicks * rate / MusicCues.ticks : before
            length = min(shortest, max(PlaybackEngine.fadeInSeconds * rate, min(after, opening)))
            // A small swell in a quiet decay can shorten the measured fade. Never skip a later accent or an unknown ending.
            let trim = voices.pickup ? tail.outro + min(tail.outro / 2, 3 * rate) : min(tail.outro, 3 * rate)
            let limit = max(min((voices.quietTail ?? 0) - length, trim, longest - length), 0)
            var advance = 0.0
            if limit > 0 {
                let interval = tail.energyInterval
                let tailQuiet = tail.quietEdge(below: voices.pickup ? -25 : -30)
                // Two silent cells after an accent aren't a fade, so look one cell further back for a falling release.
                let decaying = !voices.pickup && before <= rate / MusicCues.ticks && intro.build <= shortest
                    && tailQuiet < rate && tail.fadedEnd >= 3 * interval
                let minimum = voices.pickup || decaying ? 2 * interval : rate
                if tailQuiet >= minimum { advance = min(limit, tailQuiet) }
                if voices.pickup, length == opening, limit > advance, limit >= minimum {
                    // The fade meter resolves whole seconds, so only cross its boundary into a sustained quiet release.
                    let admissible = min(limit, tail.outro + rate, max(tail.outro, tail.quietEdge(below: -12)))
                    advance = tail.pickupAdvance(into: intro, rate: rate, gainRatio: gainRatio, quiet: advance, limit: admissible)
                }
            }
            let from = tail.frames - Int(length + advance)
            return Mix(frames: Int(length), start: from, decks: nil, style: .crossfade)
        } else if shortest <= sung {
            let beatless = tail.beats == nil || intro.beats == nil
            // Two beats that never met are heard together over two bars at most
            let bars = beatless ? .infinity : 2 * barBeats * (tail.beats?.period ?? 0)
            // Detuned keys are heard together as briefly as still lands, though a fade out is kept
            let aim = heard == .detuned ? 0 : min(blendSeconds * rate, bars)
            let target = min(max(tail.outro, heard == .detuned ? 0 : intro.build, aim, shortest), longest, sung)
            length = overlap(
                target: target, limit: heard == .detuned ? target : min(longest, sung),
                tail: tail, intro: intro, voices: voices, rate: rate
            )
            if beatless {
                // Only swap bass on an unsynced blend when both windows carry local bass cues.
                let localBass = tail.bass && intro.bass
                    && (tail.cues?.detail ?? .singing) > .singing && (intro.cues?.detail ?? .singing) > .singing
                let swap = localBass ? bassTrade(
                    trade(intro, length, rate), tail: tail, intro: intro, start: tail.frames - Int(length), frames: Int(length), rate: rate, decks: nil
                ) : nil
                style = .blend(trade: swap)
            } else {
                style = .sweep(skew: false)
            }
        } else {
            // Even the narrow centre of a skewed sweep must fit between the singers.
            length = min(shortest, max(PlaybackEngine.fadeInSeconds * rate, sung))
            style = .sweep(skew: true)
        }
        let frames = Int(length)
        return Mix(frames: frames, start: tail.frames - frames, decks: nil, style: style)
    }

    /// A drop on the one: the incoming's first downbeat on an outgoing downbeat past its last word, or on a beat, its
    /// lead-in under the outgoing and the outgoing washed away from there to its end. Nil where the outgoing keeps
    /// no beat or none lands within `longest` frames
    static func drop(tail: Analysis, intro: Analysis, rate: Double, voices: Voices, heard: Harmony, longest: Double) -> Mix? {
        guard rate > 0, rate.isFinite, let out = tail.beats else { return nil }
        let sane = sanePeriod(rate: rate)
        guard sane.contains(out.period) else { return nil }
        // What the incoming plays before its first downbeat, or beat, under a bar
        let lead = intro.beats.flatMap { next -> Double? in
            guard sane.contains(next.period) else { return nil }
            let step = next.downbeat == nil ? next.period : barBeats * next.period
            return (next.downbeat ?? next.first).truncatingRemainder(dividingBy: step).rounded()
        } ?? 0
        // A word in the lead-in is heard before the landing, and must still follow the outgoing's last
        let early = max(lead - (voices.pickup ? 0 : voices.firstSung ?? .infinity), 0)
        let most = min(longest - lead, (voices.quietTail ?? voices.last ?? .infinity) - early)
        let (end, bar) = (Double(tail.frames), barBeats * out.period)
        // The outgoing's last bar, what of its fade-out is already receding, or the incoming's quiet build. A level
        // that holds is the music, however soft
        let fading = min(tail.outro, tail.quietEdge(below: -recedingDB))
        let aim = max(bar, fading, heard == .detuned ? 0 : intro.build - lead)
        let least = PlaybackEngine.fadeInSeconds * rate
        /// The shortest wash this grid leaves that covers `aim`, else the longest `most` allows
        func fit(from anchor: Double, every step: Double) -> Double? {
            let reach = end - anchor
            guard reach >= least else { return nil }
            let limit = min(most, reach)
            let last = least + (reach - least).truncatingRemainder(dividingBy: step)
            guard last <= limit else { return nil }
            let found = last + max(((min(aim, limit) - last) / step).rounded(.up), 0) * step
            return found > limit ? found - step : found
        }
        guard let wash = out.downbeat.flatMap({ fit(from: $0, every: bar) }) ?? fit(from: out.first, every: out.period) else {
            return nil
        }
        // Rounded up, so the landing never comes before the last word
        let landing = Int((end - wash).rounded(.up))
        let at = Int(lead)
        let rise = voices.pickup ? min(at, Int(pickupTicks * rate / MusicCues.ticks)) : at
        return Mix(frames: tail.frames - landing + at, start: landing - at, decks: nil, style: .drop(at: at, rise: rise))
    }
}
