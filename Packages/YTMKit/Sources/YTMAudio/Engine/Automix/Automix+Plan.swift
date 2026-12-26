import Foundation

extension Automix {
    /// How a blend is mixed
    enum Style {
        /// Equal-power curves, the bass traded over `length` frames from `at` where both items carry it
        case blend(trade: (at: Int, length: Int)?)
        /// The outgoing item low-passed away as the incoming opens from a high-pass, `skew`ed curves keeping two
        /// voices' overlap short
        case sweep(skew: Bool)
        /// The outgoing item's last beats replaced by echoes of the first, `beat` frames apart, under the incoming
        case echo(beat: Int)
        /// A skip's echo, the two items crossfaded over at most a beat and the outgoing's beat only heard again as echoes
        case skip(beat: Int)
        /// The incoming item rises over its first `rise` frames with its bass held back, lands whole on frame `at`
        /// and takes the bass there, the outgoing low-passed away from it
        case drop(at: Int, rise: Int)
        /// A plain crossfade along this curve, for skips, fallbacks and the crossfade setting
        case fade(FadeCurve)

        /// A skip's or fallback's crossfade, equal-power curves alone
        static let crossfade = Style.fade(.equalPower)
    }

    /// A planned blend of `frames` output frames from tail frame `start`, through two decks or as they are, mixed in
    /// `style`
    struct Mix {
        let frames: Int
        /// The tail frame heard at the blend's first output frame
        let start: Int
        /// Nil plays both as they are
        let decks: Decks?
        let style: Style
    }

    enum Landing { case beat, bar, phrase }

    /// Bars of lead-in, ramp and settle
    typealias Layout = (lead: Int, ramp: Int, settle: Int)

    /// A blend on one beat clock from tail frame `start`, played as they are where `stretched` is nil
    struct Synced {
        let layout: Layout
        let landing: Landing
        let start: Int
        let frames: Int
        let stretched: (clock: TempoClock, decks: Decks)?
        let trade: (at: Int, length: Int)
    }

    /// Blends on one beat clock where both have beats within `maxGap`, as they are where their tempi agree, else
    /// hands over within `room` frames, echoed out, dropped on the outgoing's beat, swept or blended
    static func plan(tail: Analysis, intro: Analysis, rate: Double, room: Int, voices: Voices, gainRatio: Float = 1) -> Mix {
        let heard: Harmony = if !voices.pickup, let outTone = tail.tone, let inTone = intro.tone {
            harmony(out: outTone.key, next: inTone.key)
        } else {
            .unknown
        }
        let longest = max(min(
            maxSeconds * rate, Double(room), half(Double(tail.frames), shortTailSeconds, rate),
            half(Double(intro.frames), shortIntroSeconds, rate)
        ), 0)
        guard !voices.pickup, let synced = synced(
            tail: tail, intro: intro, rate: rate, room: room, voices: voices, heard: heard, gainRatio: gainRatio
        ) else {
            return handover(
                tail: tail, intro: intro, rate: rate, room: room, voices: voices, heard: heard, longest: longest, gainRatio: gainRatio
            )
        }
        let (frames, start, decks) = (synced.frames, synced.start, synced.stretched?.decks)
        // A short sync can start deep into a long fade, so check a plain handover before committing both decks.
        let natural = min(longest, tail.outro)
        if natural > Double(tail.frames - start) + rate, (tail.relativeDB(at: Double(start)) ?? 0) < -15,
           let sung = voices.longest(rate: rate), sung >= natural, (voices.firstSung ?? 0) >= natural / 2 {
            let count = Int(natural)
            let late = energyCost(tail: tail, intro: intro, start: start, frames: frames, decks: decks)
            let early = energyCost(tail: tail, intro: intro, start: tail.frames - count, frames: count, decks: nil)
            if late > early + 0.5 {
                return Mix(frames: count, start: tail.frames - count, decks: nil, style: .crossfade)
            }
        }
        let trade = bassTrade(synced.trade, tail: tail, intro: intro, start: start, frames: frames, rate: rate, decks: decks)
        return Mix(frames: frames, start: start, decks: decks, style: .blend(trade: trade))
    }

    /// Keep the bar and tempo rules, then listen for the best place to change songs.
    static func synced(
        tail: Analysis, intro: Analysis, rate: Double, room: Int, voices: Voices, heard: Harmony, gainRatio: Float = 1
    ) -> Synced? {
        guard let out = tail.beats, let next = intro.beats else { return nil }
        let (po, end) = (out.period, Double(tail.frames))
        // Skip bogus saved periods outside real musical tempi before dividing or rounding to Int
        let sane = sanePeriod(rate: rate)
        guard sane.contains(po), sane.contains(next.period) else { return nil }
        let pi = fold(next.period, to: po)
        // No slack past the limit, as the stretch refuses any speed over it
        guard max(po / pi, pi / po) <= 1 + maxGap else { return nil }
        let span = spanSeconds * rate
        let outSpan = half(end, tailSeconds, rate)
        let inSpan = min(span, Double(intro.frames), half(Double(intro.frames), introSeconds, rate))
        let inBeatsPerClock = pi / next.period
        // When the incoming folds down to match a faster outgoing, whole incoming bars span multiple clock bars
        let barMultiple = inBeatsPerClock < 0.75 ? min(max(Int((1 / inBeatsPerClock).rounded()), 1), phrases[0]) : 1
        let canStretch = Stretch.Reader.rates.contains(rate)
        let (outBPM, inBPM) = (60 * rate / po, 60 * rate / pi)
        let gap = max(0, abs(outBPM - inBPM) - 4 * max(outBPM, inBPM).ulp)
        let tailHasPhrases = tail.cues?.hasPhrases == true
        let introHasPhrases = intro.cues?.hasPhrases == true
        let bestPossible = (tailHasPhrases ? 1.0 : 0) + (introHasPhrases ? 1.0 : 0)
        let earliest = max(0, end - Double(room), end - span)
        // The end of an unsung fade-out may be given up, from where it has fallen 9 dB under the loud level.
        let quietEnd = tail.quietEdge(below: -9)
        let trim = max(min(tail.outro, voices.quietTail ?? 0, quietEnd), 0)
        // Giving up the final bars must buy at least half a phrase marker's worth of improvement. A further step back,
        // or the beat over the bar, must win by half a dB's worth past that, so ties fall one way at any sample rate.
        let (earlierCost, margin) = (0.5, 1.0 / 24)
        let accentEdge = tail.outro > 0 && tail.hasEnergy ? quietEnd + po / 2 : .infinity
        func skipsAccent(ending: Double) -> Bool {
            let skipped = end - ending
            return skipped > po && skipped > accentEdge
        }
        // Where a window has no cues, the outgoing counts as sung up to its last word and the incoming from its first.
        let sungOut = voices.singing?.out ?? voices.last.map { [0..<max(end - $0, 0)] } ?? []
        let sungIn = voices.singing?.into ?? voices.first.map { [min($0, Double(intro.frames))..<Double(intro.frames)] } ?? []
        enum Attempt { case normal, asIsOnly, marked }
        func fit(o0: Double, step: Double, d: Double, barred: Bool, trying list: some Sequence<Layout>) -> (plan: Synced?, score: Double) {
            var best: Synced?
            // Ranked with what a faded outgoing costs, and without, as a fade alone never costs the bar, the phrase or 4 bars.
            var bestScore = -Double.infinity, unfadedScore = -Double.infinity
            var matched = 0.0, bestDip = 0.0
            var minimumStartDB = -Double.infinity
            // Compare the beat fallback against the same bar ending that earned this score.
            func rankedPlan() -> (plan: Synced?, score: Double) {
                guard barred, let best else { return (best, unfadedScore) }
                let used = best.stretched?.decks.outgoing.songFrames(Double(best.frames)) ?? Double(best.frames)
                return (best, skipsAccent(ending: Double(best.start) + used) ? unfadedScore - 2 : unfadedScore)
            }
            var triedAsIs: Set<Int> = []
            // Lands `back` steps before the last, giving up no more than `trim` frames of the ending.
            func consider(_ layout: Layout, _ attempt: Attempt = .normal, back: Int = 0, trim: Double = 0) {
                let earlier = back > 0
                let bars = layout.lead + layout.ramp + layout.settle
                if barred, barMultiple > 1, !bars.isMultiple(of: barMultiple) { return }
                let beats = barBeats * Double(bars)
                let asIs = gap * (d + beats * po) <= maxDrift * 60 * rate
                if !asIs, !canStretch || attempt == .asIsOnly { return }
                // Without a ramp, all layouts of a given length share the same landings.
                if asIs, !triedAsIs.insert(bars << 16 | back).inserted { return }
                // Decide on the decoder's sample grid. A rescaled downbeat can extend a fraction of a frame past the end.
                let closest = ((end - beats * po - o0) / step).rounded()
                let pastEnd = (o0 + closest * step + beats * po).rounded() > end
                let k = closest - (pastEnd ? 1 : 0) - Double(back)
                guard k >= 0 else { return }
                let landing = o0 + k * step
                let last = (landing + beats * po).rounded()
                // Centre native-speed drift at equal gain. Folded tempos keep their first strong beat exact.
                let drift = pi == next.period ? beats * (pi - po) / 2 : 0
                let pickup = asIs ? d + drift : d / pi * po
                let s = (landing - pickup).rounded()
                guard s >= earliest, last - s <= outSpan else { return }
                let start = Int(s)
                if attempt == .marked, let best, (best.stretched == nil) != asIs || skipsAccent(ending: last) { return }
                let tolerance = attempt == .marked ? 1 / MusicCues.ticks : Double.infinity
                let entry = tailHasPhrases && tail.cues?.phrase(near: landing / rate, tolerance: min(tolerance, po / (2 * rate))) == true
                let maxEdges = (entry ? 1.0 : 0) + (introHasPhrases ? 1.0 : 0)
                guard maxEdges - (earlier ? earlierCost : 0) > bestScore else { return }
                // The ramp settles at native speed, so allow one frame for rounding before building either stretch curve.
                if attempt == .marked, !entry || matched > 0 {
                    guard entry || matched == 0, introHasPhrases else { return }
                    let expected = asIs ? last - s : (beats + (landing - s) / po) * pi
                    guard intro.cues?.phrase(near: expected / rate, tolerance: tolerance + 1 / rate) == true else { return }
                }
                let stretched: (clock: TempoClock, decks: Decks)?
                if asIs {
                    stretched = nil
                } else {
                    guard Double(layout.settle) * barBeats * pi >= Double(Stretch.Vocoder.settleLength) else { return }
                    let clock = TempoClock(
                        first: (s - landing) / po, outPeriod: po, inPeriod: pi, rampFrom: barBeats * Double(layout.lead),
                        rampTo: barBeats * Double(layout.lead + layout.ramp), end: beats
                    )
                    guard let decks = clock.decks else { return }
                    stretched = (clock, decks)
                }
                let decks = stretched?.decks
                let frames = Int((stretched?.clock.frames ?? last - s).rounded())
                // Rounding the output duration can shift the last source sample on a ramp.
                if earlier, end - s - Double(decks?.outgoing.song(at: frames) ?? frames) > trim { return }
                let playedIntro = decks?.incoming.songFrames(Double(frames)) ?? Double(frames)
                guard playedIntro.rounded() <= inSpan,
                      let cost = voices.cost(tail: end, start: s, frames: Double(frames), decks: decks, rate: rate)
                else { return }
                // An equal-power fade holds a deck over half gain for two thirds of it. No voice sung there may smear.
                if let clock = stretched?.clock, let decks {
                    let (third, twoThirds) = (Double(frames) / 3, 2 * Double(frames) / 3)
                    let ending = sungOut.last { decks.outgoing.playedFrames($0.lowerBound - s) < twoThirds }
                        .map { min(decks.outgoing.playedFrames($0.upperBound - s), twoThirds) } ?? 0
                    let opening = sungIn.first { decks.incoming.playedFrames($0.upperBound) > third }
                        .map { max(decks.incoming.playedFrames($0.lowerBound), third) } ?? Double(frames)
                    // The outgoing strays most at its last audible word, the incoming at its first.
                    if abs(po / clock.period(at: ending) - 1) >= sungStretch || abs(pi / clock.period(at: opening) - 1) >= sungStretch { return }
                }
                // Nor may the incoming play alone off its own speed, the outgoing 12 dB under it as it takes over.
                if let clock = stretched?.clock, let decks {
                    for (part, lead) in [(1.0 / 3, -4.75), (0.5, 0), (2.0 / 3, 4.75)] {
                        let at = part * Double(frames)
                        guard abs(pi / clock.period(at: at) - 1) >= 0.05, let out = tail.relativeDB(at: s + decks.outgoing.songFrames(at)),
                              let into = intro.relativeDB(at: decks.incoming.songFrames(at)) else { continue }
                        if into - out + lead >= 12 { return }
                    }
                }
                // A phrase boundary offsets a word moving a sixth of the fade towards silence.
                let exit = introHasPhrases && intro.cues?.phrase(near: playedIntro / rate, tolerance: min(tolerance, pi / (2 * rate))) == true
                let edges = (entry ? 1.0 : 0) + (exit ? 1.0 : 0)
                if attempt == .marked, edges <= matched || cost > 1 / 6 || playedIntro < intro.build { return }
                let score = edges - 6 * cost - (earlier ? earlierCost : 0)
                guard score > bestScore else { return }
                let dip = energyCost(tail: tail, intro: intro, start: start, frames: frames, decks: decks)
                // A shorter rescue still needs to cover the build and keep the handover audible.
                if let best, bars < min(phrases[2], best.layout.lead + best.layout.ramp + best.layout.settle),
                   playedIntro < intro.build || dip > 1 { return }
                if attempt == .marked, let best, let singing = voices.singing {
                    if earlier, dip > 0.5 { return }
                    guard dip <= bestDip, start <= best.start || dip < bestDip - 0.25 || playedIntro >= intro.build + tail.outro else { return }
                    let previous = singing.boundaries(start: Double(best.start), frames: Double(best.frames), decks: best.stretched?.decks)
                    let proposed = singing.boundaries(start: s, frames: Double(frames), decks: decks)
                    guard proposed.last <= max(0, previous.last), proposed.first >= min(1, previous.first) else { return }
                    if let old = tail.relativeDB(at: Double(best.start)), let level = tail.relativeDB(at: s) {
                        minimumStartDB = max(minimumStartDB, old - 3)
                        if level < minimumStartDB { return }
                    }
                }
                // Detuned keys clash less the further the outgoing has faded.
                let middle = Double(frames) / 2
                let faded = heard == .detuned ? 0 : tail.fadedCost(at: s + (decks?.outgoing.songFrames(middle) ?? middle))
                let ranked = score - dip - faded
                guard ranked > bestScore + (back > 1 ? margin : 0) else { return }
                (bestScore, unfadedScore) = (ranked, score - dip)
                matched = edges
                bestDip = dip
                var bar = tradedBar(for: layout, bars: bars, asIs: asIs, barred: barred, barMultiple: barMultiple)
                if barred, tail.bass, intro.bass {
                    let instrumental = (voices.quietTail ?? 0) >= end - s && (voices.firstSung ?? 0) >= playedIntro
                    bar = handoff(
                        preferred: bar, bars: bars, multiple: barMultiple, ramp: asIs ? nil : layout.lead...(layout.lead + layout.ramp),
                        outgoing: tail.cues, incoming: intro.cues, landing: landing / rate, pickup: d / rate, outPeriod: po / rate, inPeriod: pi / rate,
                        fadeStart: instrumental ? (end - tail.outro) / rate : .infinity
                    )
                }
                // A 1-bar blend trades mid-bar rather than at its final frame
                let traded = bars == 1 ? barBeats / 2 : barBeats * Double(bar)
                let at = stretched?.clock.frame(at: traded) ?? pickup + traded * po
                let landed: Landing = barred ? (phrases.contains(bars) && heard != .detuned ? .phrase : .bar) : .beat
                best = Synced(
                    layout: layout, landing: landed, start: start, frames: frames, stretched: stretched,
                    trade: trade(ending: at, over: (stretched?.clock.period(at: at) ?? po) / 2, frames: Double(frames))
                )
            }
            for layout in list {
                // Try two bars if a full phrase would bury a word or leave a deep dip.
                if unfadedScore >= -1, layout.lead + layout.ramp + layout.settle < phrases[2] { break }
                consider(layout)
                if bestScore == bestPossible || (heard == .detuned && bestScore >= -1) { break }
                // Earlier steps may find a phrase or stronger audio inside an unsung fade.
                if heard != .detuned {
                    for back in stride(from: 1, through: Int(trim / step), by: 1) where bestScore < bestPossible - earlierCost {
                        consider(layout, back: back, trim: trim)
                    }
                }
            }
            let conflicting = heard == .apart || heard == .detuned
            var beatBaseline: Double?
            if barred, let found = best, unfadedScore >= -1 || (heard != .detuned && bestDip == 0),
               bestPossible > matched, voices.singing != nil, tail.hasEnergy, intro.hasEnergy,
               (!conflicting && intro.build == 0) || tail.quietEdge(below: -45) < barBeats * po {
                // Keep a better beat fallback when a new phrase only beats the weak bar it replaces.
                if unfadedScore < -1 { beatBaseline = rankedPlan().score }
                // A marked phrase can span an odd number of bars. Keep the tempo ramp gentle and both words at least as loud.
                let count = found.layout.lead + found.layout.ramp + found.layout.settle
                let fixed = conflicting || (found.stretched == nil && gap > 0)
                let limit = fixed ? count : phrases[0]
                let needed = max(1, min(found.layout.ramp, Int((gap / slope).rounded(.up))))
                // A quieter intro needs the full handover, so only shorten it with measured levels at playback gain.
                let canShorten = (tail.levelChange(into: intro, gainRatio: gainRatio) ?? -.infinity) >= -Double(quietDB)
                let quiet = trim >= step ? min(trim, tail.quietEdge(below: -30)) : 0
                for bars in (needed + 1)..<(limit + 1) where bars >= count || canShorten {
                    let ramp = max(needed, bars - 2)
                    let layout = (bars - ramp - 1, ramp, 1)
                    if bars != count { consider(layout, .marked) }
                    if quiet >= step, bestScore < bestPossible - earlierCost { consider(layout, .marked, back: 1, trim: quiet) }
                    if matched == bestPossible { break }
                }
            }
            // Slow tempi with tight voices still sync cleanly over one bar when tempi already agree
            if best == nil, barMultiple == 1, barBeats * po >= 2.0 * rate { consider((0, 0, 1), .asIsOnly) }
            if let beatBaseline { return (best, beatBaseline) }
            return rankedPlan()
        }
        // Keep strong beats lined up across both double-time and half-time folds
        let inBeat = next.downbeat.flatMap { pi > 1.5 * next.period ? $0.truncatingRemainder(dividingBy: pi) : nil } ?? next.first
        let (outBeat, outStep) = out.downbeat.flatMap { bar -> (Double, Double)? in
            guard barMultiple > 1 else { return nil }
            let stride = Double(barMultiple) * po
            return (bar.truncatingRemainder(dividingBy: stride), stride)
        } ?? (out.first, po)
        func aligned(trying list: ArraySlice<Layout>) -> Synced? {
            guard let outBar = out.downbeat, let inBar = next.downbeat else {
                return fit(o0: outBeat, step: outStep, d: inBeat, barred: false, trying: list).plan
            }
            let bar = fit(o0: outBar, step: barBeats * po, d: inBar, barred: true, trying: list)
            if bar.score >= -1 { return bar.plan }
            // Stick with the bar unless a short beat-aligned landing makes the handover much cleaner.
            let short = list.lazy.filter { $0.lead + $0.ramp + $0.settle <= phrases[2] }
            let beat = fit(o0: outBeat, step: outStep, d: inBeat, barred: false, trying: short)
            return beat.score > bar.score + earlierCost + margin ? beat.plan : bar.plan
        }
        func blend(within most: Int) -> Synced? {
            // Keys apart never take the longer phrase a wide tempo gap falls back to
            let candidates = layouts(
                gap: gap, most: most, detuned: heard == .detuned, outroBars: min(tail.outro, maxSeconds * rate) / (barBeats * po)
            ).filter { heard != .apart || $0.lead + $0.ramp + $0.settle <= most }
            // The steepest ramp comes last in the list, and is tried only where nothing gentler fits on the bar or the beat.
            let gentle = candidates.prefix { gap <= steepSlope * Double($0.ramp) }
            let steepest = candidates[gentle.endIndex...]
            return aligned(trying: gentle) ?? (steepest.isEmpty ? nil : aligned(trying: steepest))
        }
        guard voices.known, heard == .apart else { return blend(within: voices.known ? phrases[0] : unsungBars) }
        // Keys apart run 8 bars where both carry bass, as the trade keeps the low end to one song, so it has to hold.
        if tail.bass, intro.bass {
            guard let found = blend(within: phrases[1]) else { return nil }
            let traded = bassTrade(
                found.trade, tail: tail, intro: intro, start: found.start, frames: found.frames, rate: rate, decks: found.stretched?.decks
            )
            if traded != nil || found.layout.lead + found.layout.ramp + found.layout.settle <= unsungBars { return found }
        }
        return blend(within: unsungBars)
    }

    /// The bar where the bass trades, near the ramp's centre and snapped onto an interior incoming bar when half-time folds
    private static func tradedBar(for layout: Layout, bars: Int, asIs: Bool, barred: Bool, barMultiple: Int) -> Int {
        let mid = max(asIs ? bars / 2 : layout.lead + (layout.ramp + 1) / 2, 1)
        guard barred, barMultiple > 1, !mid.isMultiple(of: barMultiple), bars > barMultiple else { return mid }
        let interior = 1...(bars - 1)
        let rampEnd = min(layout.lead + layout.ramp, bars - 1)
        let range = asIs || layout.lead > rampEnd ? interior : max(layout.lead, 1)...rampEnd
        let snap = { (within: ClosedRange<Int>) in
            within.filter { $0.isMultiple(of: barMultiple) }.min {
                let (a, b) = (abs($0 - mid), abs($1 - mid))
                return a == b ? $0 > $1 : a < b
            }
        }
        return snap(range) ?? snap(interior) ?? mid
    }

    // Shorten the lead-in to a bar first, then the settle.
    private static let layoutEnds = (1...leadBars).reversed().map { ($0, settleBars) } + (1..<settleBars).reversed().map { (1, $0) }

    /// The layouts tried for a tempo gap of `bpm`, in order, `most` bars at most else the shortest phrase up to 8 that
    /// holds one under `steepSlope`, a detuned pair's covering an `outroBars` fade-out within 16
    static func layouts(gap bpm: Double, most: Int, detuned: Bool, outroBars: Double) -> [Layout] {
        if detuned {
            // Detuned keys are heard together as briefly as still lands, though the lead-in keeps a fade-out, so those
            // covering it shortest first then the rest longest first, a gentle ramp first at equal length
            let (least, steep) = (max(Int((bpm / slope).rounded(.up)), 1), max(Int((bpm / steepSlope).rounded(.up)), 1))
            let fade = Int(outroBars.rounded(.up))
            let ramps: [Int] = steep < least ? [least, steep] : [least]
            var all: [Layout] = []
            // Never past the 16 bars of any other pair
            for ramp in ramps where ramp + 2 <= phrases[0] {
                let leads = 1...min(max(fade - ramp - 1, 1), phrases[0] - ramp - 1)
                all += leads.map { (lead: $0, ramp: ramp, settle: 1) }
            }
            func rank(_ layout: Layout) -> (Int, Int, Int) {
                let bars = layout.lead + layout.ramp + layout.settle
                return bars >= fade ? (0, bars, -layout.ramp) : (1, -bars, -layout.ramp)
            }
            let sorted = all.sorted { rank($0) < rank($1) }
            // Zero-lead layouts come last so tight voices or half-time incoming bars still sync when longer ones cannot
            let brief = ramps.filter { $0 + 1 <= phrases[0] }.map { (lead: 0, ramp: $0, settle: 1) }.sorted { rank($0) < rank($1) }
            return sorted + brief
        }
        var choices: [Layout] = []
        choices.reserveCapacity(12)
        func appendPhrase(_ bars: Int) {
            let start = choices.count
            for (lead, settle) in layoutEnds {
                let ramp = bars - lead - settle
                if ramp >= 1, bpm <= slope * Double(ramp) { choices.append((lead, ramp, settle)) }
            }
            // Use the steeper ramp only if no gentle one fits the phrase.
            let ramp = bars - 2
            if choices.count == start, ramp >= 1, bpm <= steepSlope * Double(ramp) {
                choices.append((1, ramp, 1))
            }
        }
        // Eight bars where a gentle ramp fits them, otherwise sixteen.
        let top = bpm <= slope * Double(phrases[1] - 2) ? phrases[1] : phrases[0]
        for bars in phrases where bars <= min(top, most) { appendPhrase(bars) }
        if choices.isEmpty, bpm > steepSlope * Double(phrases[2] - 1) {
            // Past the limit, and past 4 bars straight in, only try the shortest phrase up to eight bars that fits.
            for bars in phrases.reversed() where bars > most && bars <= phrases[1] {
                appendPhrase(bars)
                if !choices.isEmpty { break }
            }
        }
        // The steepest ramps come last, each shorter than any before it and none past `most`, 8 bars, then 4 or 2 straight in.
        for (lead, bars) in [(1, phrases[1]), (0, phrases[2]), (0, 2)] {
            let shortest = choices.last.map { $0.lead + $0.ramp + $0.settle } ?? .max
            let ramp = bars - lead - 1
            if bars < shortest, bars <= most, bpm <= rescueSlope * Double(ramp) { choices.append((lead, ramp, 1)) }
        }
        return choices
    }

    /// The bass trade over half a beat, ending on the incoming item's bar line nearest midway, or its beat
    static func trade(_ intro: Analysis, _ length: Double, _ rate: Double) -> (at: Int, length: Int) {
        guard let beats = intro.beats, sanePeriod(rate: rate).contains(beats.period) else {
            let tradeLength = tradeSeconds * rate
            return trade(ending: (length + tradeLength) / 2, over: tradeLength, frames: length)
        }
        let (first, step) = beats.downbeat.map { ($0, barBeats * beats.period) } ?? (beats.first, beats.period)
        let k = max(((length / 2 - first) / step).rounded(), 0)
        return trade(ending: first + k * step, over: beats.period / 2, frames: length)
    }

    /// A bass trade over `length` frames ending at `end`, kept within a blend of `frames`
    private static func trade(ending end: Double, over length: Double, frames: Double) -> (at: Int, length: Int) {
        let length = min(length, frames)
        return (Int(min(max(end - length, 0), frames - length)), max(Int(length), 1))
    }

    /// An item shorter than `seconds` is blended over half of it at most
    private static func half(_ frames: Double, _ seconds: Double, _ rate: Double) -> Double {
        frames < seconds * rate ? frames / 2 : .infinity
    }
}
