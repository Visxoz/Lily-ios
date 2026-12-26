import Foundation

/// Hands a pair over where no blend on one clock is found: echoed out, dropped on the one, else faded, blended or swept
extension Automix {
    /// How far under its loud level a tail is clearly on its way out, in dB, where a drop takes a fade-out over
    private static let recedingDB = 9.0
    /// Cue ticks a sung opening comes up over, so its first word is heard
    private static let pickupTicks = 3.0
    /// An unsynced blend's aim where the outgoing neither fades nor the incoming builds, in seconds
    static let blendSeconds = 8.0
    /// A handover any shorter is heard as a cut, in seconds
    private static let cutSeconds = 1.0
    /// The bars a drop's incoming may play before it lands, further only for a longer build
    private static let dropBars = 4.0
    /// The hole that has a drop look past its usual place, what it must save there and what landing off the bar costs, in
    /// `DropLevels` seconds
    private static let audibleHole = 0.1, worthMoving = 0.2, offBarCost = 0.2
    /// How much better a later place must be, so ties fall one way at any sample rate
    private static let tieCost = 0.013

    /// The outgoing's hard end echoed out, else the incoming dropped on its beat, else a blend over its fade-out or
    /// the incoming's build within `longest` frames, short or swept where the two voices come close
    static func handover(
        tail: Analysis, intro: Analysis, rate: Double, room: Int, voices: Voices, heard: Harmony, longest: Double, gainRatio: Float
    ) -> Mix {
        let shortest = min(minSeconds * rate, longest)
        let sung = voices.longest(rate: rate) ?? .infinity
        let after = voices.quietTail ?? .infinity
        let before = voices.firstSung ?? .infinity
        let (length, style): (Double, Style)
        if !voices.pickup, let (found, beat) = tail.echo(longest: min(longest, sung, after), rate: rate) {
            (length, style) = (found, .echo(beat: Int(beat.rounded())))
        } else if let dropped = drop(
            tail: tail, intro: intro, rate: rate, room: room, voices: voices, heard: heard, longest: longest, gainRatio: gainRatio
        ) {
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
            // Two beats that never met are heard together over two bars at most, and with no beat each singer is
            // kept above half gain
            let most = beatless ? 3 * min(after, before) : 2 * barBeats * (tail.beats?.period ?? 0)
            // Detuned keys are heard together as briefly as still lands, though a fade out is kept
            let aim = heard == .detuned ? 0 : min(blendSeconds * rate, most)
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

    /// A drop on the one: an incoming downbeat on an outgoing downbeat or beat past its last word, the outgoing washed
    /// away from there, placed to keep the music up. Nil where no beat lands within `longest` frames
    private static func drop(
        tail: Analysis, intro: Analysis, rate: Double, room: Int, voices: Voices, heard: Harmony, longest: Double, gainRatio: Float
    ) -> Mix? {
        guard rate > 0, rate.isFinite, let out = tail.beats else { return nil }
        let sane = sanePeriod(rate: rate)
        let quiet = voices.quietTail ?? voices.last
        // A sung opening is never laid over an ending whose singing is unknown
        guard sane.contains(out.period), !voices.pickup || quiet != nil else { return nil }
        let next = intro.beats.flatMap { sane.contains($0.period) ? $0 : nil }
        // What the incoming plays before its first downbeat, or beat, under a bar
        let lead = next.map {
            ($0.downbeat ?? $0.first).truncatingRemainder(dividingBy: $0.downbeat == nil ? $0.period : barBeats * $0.period).rounded()
        } ?? 0
        let first = voices.pickup ? 0 : voices.firstSung ?? .infinity
        // The most wash after the lead-in, as a word heard in it must still follow the outgoing's last
        let limit = min(longest - lead, (quiet ?? .infinity) - max(lead - first, 0))
        let (end, bar) = (Double(tail.frames), barBeats * out.period)
        // Slack on each rounding, so a landing right on the grid falls the same way at any sample rate
        let tie = 1e-6
        // The outgoing's last bar, what of its fade-out is already receding, or the incoming's quiet build. A level
        // that holds is the music, however soft
        let fading = tail.hasEnergy ? min(tail.outro, tail.quietEdge(below: -recedingDB)) : tail.outro
        let aim = max(bar, fading, heard == .detuned ? 0 : intro.build - lead)
        let least = PlaybackEngine.fadeInSeconds * rate
        /// The shortest wash this grid leaves that covers `aim`, else the longest `limit` allows
        func fit(from anchor: Double, every step: Double) -> Double? {
            let reach = end - anchor
            guard reach >= least else { return nil }
            let room = min(limit, reach)
            let last = least + (reach - least).truncatingRemainder(dividingBy: step)
            guard last <= room else { return nil }
            let found = last + max(((min(aim, room) - last) / step - tie).rounded(.up), 0) * step
            return found > room + tie * step ? found - step : found
        }
        // A downbeat that leaves under half of what was aimed for gives way to a beat that leaves more
        let onBar = out.downbeat.flatMap { fit(from: $0, every: bar) }.flatMap { 2 * $0 >= min(aim, limit) - tie * bar ? $0 : nil }
        guard let wash = onBar ?? fit(from: out.first, every: out.period) else { return nil }
        // Under a second is a cut, so the incoming starts sooner under the outgoing's last words where its own first
        // still follows them, by a bar of its own or with no beat an outgoing bar
        let slack = min(longest - wash, first + (quiet ?? .infinity) - wash)
        let sooner = next.map { lead + barBeats * $0.period } ?? min(bar, slack)
        let cut = cutSeconds * rate
        var place = (landing: end - wash, at: lead + wash < cut && sooner + wash >= cut && sooner <= slack ? sooner : lead, wash: wash)
        // A word sung in the lead-in is up in time to be heard
        let opening = max(first, pickupTicks * rate / MusicCues.ticks)
        // Detuned keys keep their brief place, as a hole is filled by more of both
        let levels = voices.known && heard != .detuned ? DropLevels(
            tail: tail, intro: intro, rate: rate, gainRatio: gainRatio, opening: opening, clashes: next != nil
        ) : nil
        if let levels, let quiet, case let usual = levels.cost(place, below: .infinity), usual.hole > audibleHole {
            // Weigh every beat with the incoming let in up to 4 bars or its build sooner, the end of an unsung fade-out
            // given up as a synced blend may, and none cut shorter than a bar, or washed under a beat, to do it
            let inBar = next.map { barBeats * $0.period } ?? bar
            let most = max(intro.build + inBar / 2, dropBars * inBar)
            let spare = min(fading, quiet)
            let downbeat = out.downbeat.map { (($0 - out.first) / out.period).rounded() }
            let (fewest, shortest) = (min(place.at + place.wash, bar) - tie * bar, min(place.wash, out.period) - tie * bar)
            var best = usual.hole + usual.rest + (onBar == nil && downbeat != nil ? offBarCost : 0) - worthMoving
            var beat = max(((end - longest - spare - out.first) / out.period).rounded(.up), 0)
            while case let landing = out.first + beat * out.period, end - landing >= shortest {
                let left = end - landing
                let offBar = downbeat.map { (beat - $0).truncatingRemainder(dividingBy: barBeats) != 0 } ?? false
                beat += 1
                guard left <= quiet else { continue }
                for at in stride(from: lead, through: min(most, landing, longest - shortest, first + quiet - left), by: inBar) {
                    let tried = (landing: landing, at: at, wash: min(left, longest - at))
                    guard left - tried.wash <= spare, left + at <= Double(room), at + tried.wash >= fewest else { continue }
                    let (hole, rest) = levels.cost(tried, below: best)
                    let cost = hole + rest + (offBar ? offBarCost : 0)
                    if cost < best - tieCost { (best, place) = (cost, tried) }
                }
            }
        }
        // Rounded up, so the landing never comes before the last word
        let landing = Int(place.landing.rounded(.up)), at = Int(place.at)
        let frames = at + min(Int(place.wash), tail.frames - landing)
        return Mix(frames: frames, start: landing - at, decks: nil, style: .drop(at: at, rise: Int(min(place.at, opening))))
    }
}
