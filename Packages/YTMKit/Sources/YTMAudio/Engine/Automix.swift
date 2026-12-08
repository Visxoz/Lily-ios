import Foundation
import os

/// Plans a blend on the bar or beat, both items stretched onto one beat clock and two voices kept apart, and mixes it
/// by trading bass, sweeping filters or echoing out
enum Automix {
    /// The outgoing item's end analysed, the model's window, room for the longest blend and the music before it, which
    /// sets its loud level
    static let tailSeconds = 30.0
    /// The incoming item's start analysed, for its build, voice and beats
    static let introSeconds = 30.0
    /// The most song seconds either deck plays through a synced blend, as the beat model's grid spans no more
    static let spanSeconds = BeatMel.seconds
    /// An unsynced blend's shortest and longest
    static let minSeconds = 3.0
    static let maxSeconds = 12.0
    /// Below these an item is blended over half of itself at most without a beat, as before the windows grew
    private static let shortTailSeconds = 20.0, shortIntroSeconds = maxSeconds
    /// 2.5 ms steps, so two items' beats, each fitted within a step, line up within 5 ms, short of a flam
    static let hopsPerSecond = 400
    /// How far under its loudest an intro is still building, in dB, half the amplitude
    private static let quietDB: Float = 6
    /// The least a fade-out falls a second, in dB, a level that holds is the music, however soft
    private static let fadeDBPerSecond: Float = 1
    /// How long a level must hold to count as held, so a slow fade's wavering doesn't
    private static let heldSeconds = 5
    /// How much quieter than a later second a second may be within a fade, in dB, any more is the music's own bars
    private static let swellDB: Float = 3
    /// How far under the loud level a held level is a noise floor a fade ends in, as tape hiss, in dB
    private static let hissDB: Float = 30
    /// How far under the loud level a fade-out ends, at least, in dB, an item ending above it stops
    private static let fadedDB: Float = 20
    /// The furthest the two items' beats may drift apart over a blend played as they are, in beats
    private static let maxDrift = 0.1
    /// The widest folded tempo gap met on the clock, as a ratio less 1, within the stretch's 30 percent
    static let maxGap = 0.25
    /// Synced blends are whole phrases of these many bars, longest first
    private static let phrases = [16, 8, 4]
    /// Bars of the clock before the ramp and after it, at most
    private static let leadBars = 4, settleBars = 2
    /// The ramp's steepest in BPM per bar, then the steeper one tried before giving up on the beat
    private static let slope = 2.5, steepSlope = 5.0
    /// The most bars a blend runs where either song's singing is unknown or the keys are apart
    private static let unsungBars = 4
    /// Beats to a bar
    static let barBeats = 4.0
    /// The share of an item's energy that must be bass for it to carry bass
    private static let bassShare = 0.15
    /// How close to its loud level an item ending without a fade ends, in dB, for it to stop hard
    private static let hardDB: Float = 6
    /// The most beats an echo out replaces
    private static let echoBeats = 4.0
    /// How far the incoming item's first word may come before the outgoing's timed last line ends, in seconds, as
    /// line-timed lyrics hold each line until the next, past its singing
    static let sungSlackSeconds = 1.5
    /// Where the bass splits from the rest
    static let bassHz = 160.0
    /// The low-pass whose remainder is the highs, snares and hats, gentle as a steep split found fewer beats and
    /// more wrong ones
    private static let highHz = 2_000.0
    /// The bass trade's length with no beat to time it
    private static let tradeSeconds = 0.5

    /// A steady beat in frames, between beats, to the first, and to the first downbeat of a bar of four should one
    /// stand out
    struct Beats: Codable, Equatable {
        let period: Double
        let first: Double
        let downbeat: Double?
    }

    /// What a blend is planned on, from one item's frames
    struct Analysis: Codable, Equatable {
        let frames: Int
        let beats: Beats?
        /// Bass is a good share of it, for trading
        let bass: Bool
        /// Where it is sung and its tonal evidence, nil unknown
        let voice: Voice?
        let tone: Tone?
        /// Frames the item fades out over, from an end `fadedDB` under its loud level back to where its level last
        /// held or last swelled, 0 for an ending that stops or holds a softer level to the end
        fileprivate let outro: Double
        /// Frames before the item first sounds near the loudest of its first `shortIntroSeconds`, as before the windows
        /// grew, so a build later than an unsynced blend runs is not waited for
        fileprivate let build: Double
        /// Its last second comes near its loud level
        fileprivate let endsLoud: Bool

        /// From the smoothed loudness at each hop in dB, summed up small enough to keep
        fileprivate init(frames: Int, hop: Int, level: [Float], beats: Beats?, bass: Bool, voice: Voice?, tone: Tone?) {
            // The level's 90th percentile, the item at its loud, not a peak
            let loud = level.isEmpty ? 0 : level.sorted()[level.count * 9 / 10]
            let quiet = level.prefix(Int(shortIntroSeconds) * hopsPerSecond).reduce(-Float.greatestFiniteMagnitude, max) - quietDB
            self.frames = frames
            self.beats = beats
            self.bass = bass
            self.voice = voice
            self.tone = tone
            outro = Self.fadeOut(level, loud: loud, hop: hop)
            build = level.firstIndex { $0 >= quiet }.map { Double($0 * hop) } ?? Double(frames)
            endsLoud = level[max(level.count - hopsPerSecond, 0)...].contains { $0 >= loud - hardDB }
        }

        private static func fadeOut(_ level: [Float], loud: Float, hop: Int) -> Double {
            guard let end = level.last, end <= loud - fadedDB else { return 0 }
            let second = hopsPerSecond
            // Each second's peak, the last first
            let peaks = stride(from: level.count, through: second, by: -second).map { upTo in
                level[(upTo - second)..<upTo].reduce(-Float.greatestFiniteMagnitude, max)
            }
            guard peaks.count >= heldSeconds else { return 0 }
            let hiss = loud - hissDB
            func held(_ from: Int) -> Bool {
                let window = peaks[from..<(from + heldSeconds)]
                let (low, high) = window.reduce((Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude)) {
                    (min($0.0, $1), max($0.1, $1))
                }
                return high >= hiss && high - low <= Float(heldSeconds - 1) * fadeDBPerSecond
            }
            var seconds = (0...(peaks.count - heldSeconds)).first(where: held) ?? peaks.count - 1
            // A fade falls on to its end, so it starts after any second quieter than a later one by `swellDB`
            var loudest = -Float.greatestFiniteMagnitude
            for (j, peak) in peaks.prefix(seconds).enumerated() {
                if peak < loudest - swellDB {
                    seconds = j
                    break
                }
                loudest = max(loudest, peak)
            }
            while seconds > 0, peaks[seconds] - peaks[0] < Float(seconds) * fadeDBPerSecond {
                seconds -= 1
            }
            return Double(seconds * second * hop)
        }

        /// An echo out over the last whole beats, up to `echoBeats`, and the beat, in frames, only for an item that
        /// ends hard, with no fade-out and its last second near loud
        fileprivate func echo(longest: Double) -> (length: Double, beat: Double)? {
            guard outro == 0, endsLoud, let beats else { return nil }
            let end = Double(frames)
            let k = max(((end - echoBeats * beats.period - beats.first) / beats.period).rounded(.up), 0)
            let length = end - beats.first - k * beats.period
            return length >= beats.period && length <= longest ? (length, beats.period) : nil
        }
    }

    /// Measures each hop's energy as frames are decoded, so no samples are kept
    struct Meter {
        private let rate: Double
        private let hop: Int
        private(set) var frames = 0
        private var lows: Lows
        private var underHighs: Lows
        /// Running sums of each hop's energy, whole, bass and highs, so a stretch's mean is two lookups, in Double so
        /// a quiet stretch after a loud one keeps its precision
        private var all: [Double] = [0]
        private var low: [Double] = [0]
        private var high: [Double] = [0]
        private var sums: (all: Float, low: Float, high: Float) = (0, 0, 0)
        private var inHop = 0

        init(rate: Double, frames capacity: Int) {
            self.rate = rate
            hop = max(Int(rate) / hopsPerSecond, 1)
            lows = Lows(hz: bassHz, rate: rate)
            underHighs = Lows(hz: highHz, rate: rate)
            all.reserveCapacity(capacity / hop + 1)
            low.reserveCapacity(capacity / hop + 1)
            high.reserveCapacity(capacity / hop + 1)
        }

        mutating func add(_ channels: Crossfade.Channels, count: Int) {
            var (lows, underHighs, sums, inHop) = (self.lows, self.underHighs, self.sums, self.inHop)
            for frame in 0..<count {
                let x = (channels.left[frame] + channels.right[frame]) / 2
                let bass = lows.run(x)
                let highs = x - underHighs.run(x)
                sums.all += x * x
                sums.low += bass * bass
                sums.high += highs * highs
                inHop += 1
                if inHop == hop {
                    all.append(all[all.count - 1] + Double(sums.all / Float(hop)))
                    low.append(low[low.count - 1] + Double(sums.low / Float(hop)))
                    high.append(high[high.count - 1] + Double(sums.high / Float(hop)))
                    (sums, inHop) = ((0, 0, 0), 0)
                }
            }
            (self.lows, self.underHighs, self.sums, self.inHop) = (lows, underHighs, sums, inHop)
            frames += count
        }

        /// `seed` is the beat model's grid in frames from the meter's first, kept with its bar or none, the voice and
        /// tone kept with it
        func analysis(frames: Int, seed: Beats?, voice: Voice?, tone: Tone?) -> Analysis {
            let frames = min(frames, self.frames)
            let hops = frames / hop
            return Analysis(
                frames: frames, hop: hop, level: smooth(all, hops),
                // Strictly, so silence carries none
                beats: beats(hops, seed: seed), bass: low[hops] > bassShare * all[hops], voice: voice, tone: tone
            )
        }

        /// The beat in the first `hops`, the seed's moved onto the onsets else theirs alone with the bar from the bass
        private func beats(_ hops: Int, seed: Beats?) -> Beats? {
            // Where the bass's, highs' and whole's capped rises step up, as each stays flat while its hit is recent,
            // the bass's uncapped mark the downbeats
            var last: Float = 0
            var (onsets, hits) = ([Float](), [Float]())
            onsets.reserveCapacity(hops)
            hits.reserveCapacity(seed == nil ? hops : 0)
            for i in 0..<hops {
                let bass = Automix.rise(low, i)
                let rise = Automix.rise(all, i).bels + bass.bels + Automix.rise(high, i).bels
                onsets.append(max(rise - last, 0))
                // Only the onsets' own grid finds its bar from them
                if seed == nil { hits.append(bass.energy) }
                last = rise
            }
            let h = Double(hop)
            // The model's grid sits a little off the attacks, so it is moved onto them as the onsets' own grid sits
            if let seed {
                let moved = Automix.phased(onsets, (seed.period / h, seed.first / h)).map { $0.anchor * h - seed.first } ?? 0
                return Beats(period: seed.period, beat: seed.first + moved, downbeat: seed.downbeat.map { $0 + moved })
            }
            return Automix.beats(onsets, hits, hopRate: rate / h).map { grid in
                Beats(period: grid.period * h, first: grid.anchor * h, downbeat: downbeat(hits, grid).map { $0 * h })
            }
        }
    }

    /// How a blend is mixed
    enum Style {
        /// Equal-power curves, the bass traded over `length` frames from `at` where both items carry it
        case blend(trade: (at: Int, length: Int)?)
        /// The outgoing item low-passed away as the incoming opens from a high-pass, `skew`ed curves keeping two
        /// voices' overlap short
        case sweep(skew: Bool)
        /// The outgoing item's last beats replaced by echoes of the first, `beat` frames apart, under the incoming
        case echo(beat: Int)

        /// A crossfade's, equal-power curves alone
        static let crossfade = Style.blend(trade: nil)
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

    /// Where a synced blend lands, as the log tells it
    enum Landing: String {
        case beat = "on the beat"
        case bar = "on the bar"
        case phrase = "a phrase on the bar"
    }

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
    /// over the outgoing's fade-out or the incoming's build within `room` frames, echoed out, swept or blended
    static func plan(tail: Analysis, intro: Analysis, rate: Double, room: Int, voices: Voices) -> Mix {
        let (from, to) = (tail.tone?.key, intro.tone?.key)
        let heard = harmony(out: from, next: to)
        let (frames, start, decks, style, how, shape): (Int, Int, Decks?, Style, String, String)
        if let synced = synced(tail: tail, intro: intro, rate: rate, room: room, voices: voices, heard: heard) {
            let (lead, ramp, settle) = synced.layout
            (frames, start, decks) = (synced.frames, synced.start, synced.stretched?.decks)
            (style, how) = (.blend(trade: tail.bass && intro.bass ? synced.trade : nil), synced.landing.rawValue)
            shape = synced.stretched.map { stretched in
                let (po, pi) = (stretched.clock.outPeriod, stretched.clock.inPeriod)
                return String(format: "%d+%d+%d bars, speeds %.3f to %.3f", lead, ramp, settle, pi / po, po / pi)
            } ?? "\(lead + ramp + settle) bars as is"
        } else {
            let longest = min(
                maxSeconds * rate, Double(room), half(Double(tail.frames), shortTailSeconds, rate),
                half(Double(intro.frames), shortIntroSeconds, rate)
            )
            let shortest = min(minSeconds * rate, longest)
            let sung = voices.longest(rate: rate) ?? .infinity
            let length: Double
            if let (found, beat) = tail.echo(longest: longest), found <= sung {
                (length, style, how) = (found, .echo(beat: Int(beat.rounded())), "echoed out")
            } else if shortest <= sung {
                // Detuned keys are heard together as briefly as still lands, though a fade out is kept
                length = min(max(tail.outro, heard == .detuned ? 0 : intro.build, shortest), longest, sung)
                let beatless = tail.beats == nil || intro.beats == nil
                style = beatless ? .blend(trade: tail.bass && intro.bass ? trade(intro, length, rate) : nil) : .sweep(skew: false)
                how = "not aligned"
            } else {
                (length, style, how) = (shortest, .sweep(skew: true), "sung over")
            }
            (frames, decks, shape) = (Int(length), nil, "unsynced")
            start = tail.frames - frames
        }
        let bpm = { (beats: Beats?) in
            beats.map { (60 * rate / $0.period).formatted(.number.precision(.fractionLength(1))) + ($0.downbeat == nil ? "" : " in bars") } ?? "no"
        }
        let mixed = switch style {
        case .blend(let trade): trade == nil ? "blend" : "blend, bass traded"
        case .sweep(let skew): skew ? "skewed sweep" : "sweep"
        case .echo: "echo out"
        }
        let line = String(
            format: "Automix: %@, %@ BPM into %@ BPM, %@, %@, %@ into %@ %@", mixed, bpm(tail.beats), bpm(intro.beats), how,
            shape, Tone.name(from), Tone.name(to), String(describing: heard)
        )
        Logger.audio.debug("\(Double(frames) / rate, format: .fixed(precision: 1)) s \(line, privacy: .public)")
        return Mix(frames: frames, start: start, decks: decks, style: style)
    }

    /// The first layout whose blend lands the incoming's first downbeat, or beat, on the outgoing's and ends on one
    /// within the room, both windows and the singing, nil past `maxGap` or where either has no beat
    static func synced(tail: Analysis, intro: Analysis, rate: Double, room: Int, voices: Voices, heard: Harmony) -> Synced? {
        guard let out = tail.beats, let next = intro.beats else { return nil }
        let (po, end) = (out.period, Double(tail.frames))
        let pi = fold(next.period, to: po)
        guard max(po / pi, pi / po) <= 1 + maxGap else { return nil }
        let span = spanSeconds * rate
        let (outSpan, inSpan) = (half(end, tailSeconds, rate), min(span, half(Double(intro.frames), introSeconds, rate)))
        let downbeats = out.downbeat.flatMap { o in next.downbeat.map { (o, $0) } }
        // The outgoing's landing points from `o0` a `step` apart, and the intro frame landing on one
        let (o0, step, d) = downbeats.map { ($0.0, barBeats * po, $0.1) } ?? (out.first, po, next.first)
        let candidates = layouts(
            gap: abs(60 * rate / po - 60 * rate / pi), most: voices.known && heard != .apart ? phrases[0] : unsungBars,
            detuned: heard == .detuned, outroBars: min(tail.outro, maxSeconds * rate) / (barBeats * po)
        )
        for layout in candidates {
            let bars = layout.lead + layout.ramp + layout.settle
            let beats = barBeats * Double(bars)
            // The latest landing whose blend ends on a downbeat by the sound end
            let k = ((end - beats * po - o0) / step).rounded(.down)
            guard k >= 0 else { continue }
            let landing = o0 + k * step
            let last = landing + beats * po
            let start: Int
            let stretched: (clock: TempoClock, decks: Decks)?
            if abs(1 / po - 1 / pi) * (d + beats * po) <= maxDrift {
                (start, stretched) = (Int((landing - d).rounded()), nil)
            } else {
                start = Int((landing - d / pi * po).rounded())
                let clock = TempoClock(
                    first: (Double(start) - landing) / po, outPeriod: po, inPeriod: pi, rampFrom: barBeats * Double(layout.lead),
                    rampTo: barBeats * Double(layout.lead + layout.ramp), end: beats
                )
                guard let decks = clock.decks else { continue }
                stretched = (clock, decks)
            }
            let (s, decks) = (Double(start), stretched?.decks)
            let frames = Int((stretched?.clock.frames ?? last - s).rounded())
            guard start >= 0, s >= end - Double(room), s >= end - span, last - s <= outSpan,
                  (decks?.incoming.songFrames(Double(frames)) ?? Double(frames)) <= inSpan,
                  voices.apart(
                      tail: end, out: { decks?.outgoing.playedFrames($0 - s) ?? $0 - s }, into: { decks?.incoming.playedFrames($0) ?? $0 },
                      rate: rate
                  )
            else { continue }
            // The bass traded over half a beat ending on the downbeat at the ramp's middle, the later of two
            let traded = barBeats * Double(layout.lead + (layout.ramp + 1) / 2)
            let at = stretched?.clock.frame(at: traded) ?? d + traded * po
            let landed: Landing = downbeats == nil ? .beat : heard != .detuned ? .phrase : .bar
            return Synced(
                layout: layout, landing: landed, start: start, frames: frames, stretched: stretched,
                trade: trade(ending: at, over: (stretched?.clock.period(at: at) ?? po) / 2, frames: Double(frames))
            )
        }
        return nil
    }

    /// The layouts tried for a tempo gap of `bpm`, in order, `most` bars at most else the shortest phrase up to 8 that
    /// holds one, a detuned pair's covering an `outroBars` fade-out within 16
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
            return all.sorted { rank($0) < rank($1) }
        }
        // The lead-in shortened to a bar first, then the settle
        let ends = (1...leadBars).reversed().map { ($0, settleBars) } + (1..<settleBars).reversed().map { (1, $0) }
        func gentle(_ bars: Int) -> [Layout] {
            ends.compactMap { (lead, settle) -> Layout? in
                let ramp = bars - lead - settle
                return ramp >= 1 && bpm <= slope * Double(ramp) ? (lead, ramp, settle) : nil
            }
        }
        // The steeper ramp only where no gentle one fits the phrase
        func phrase(_ bars: Int) -> [Layout] {
            let (found, ramp) = (gentle(bars), bars - 2)
            return found.isEmpty && ramp >= 1 && bpm <= steepSlope * Double(ramp) ? [(1, ramp, 1)] : found
        }
        // 8 bars where a gentle ramp fits them, else 16
        let top = gentle(phrases[1]).isEmpty ? phrases[0] : phrases[1]
        let within = phrases.filter { $0 <= min(top, most) }.flatMap(phrase)
        guard within.isEmpty else { return within }
        // Past `most` only to 8 bars, any longer unsynced
        let shortest: [Int] = [phrases[2], phrases[1]]
        return shortest.lazy.map(phrase).first { !$0.isEmpty } ?? []
    }

    /// The bass trade over half a beat, ending on the incoming item's bar line nearest midway, or its beat
    private static func trade(_ intro: Analysis, _ length: Double, _ rate: Double) -> (at: Int, length: Int) {
        guard let beats = intro.beats else {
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

    /// `period` halved or doubled to the octave nearest `to` on a log scale, as an item in double time still lands on
    /// every other beat
    static func fold(_ period: Double, to: Double) -> Double {
        var period = period
        while period > to * 2.0.squareRoot() { period /= 2 }
        while period < to / 2.0.squareRoot() { period *= 2 }
        return period
    }
}

extension Automix.Beats {
    /// From any `beat`, counted back to its first at or past 0, and any `downbeat` on it, to its first bar's
    init(period: Double, beat: Double, downbeat: Double?) {
        let (_, first) = Automix.firstBeat((period, beat))
        let bar = downbeat.map { Int((($0 - first) / period).rounded()) }
        self.init(period: period, first: first, downbeat: bar.map { first + Double(($0 % 4 + 4) % 4) * period })
    }

    /// Kept on disk, so one with a period no clock counts is dropped rather than hang `fold` or trap
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let period = try values.decode(Double.self, forKey: .period)
        let first = try values.decode(Double.self, forKey: .first)
        let downbeat = try values.decodeIfPresent(Double.self, forKey: .downbeat)
        guard period > 0, period.isFinite, first.isFinite, downbeat?.isFinite != false else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Beats"))
        }
        self.init(period: period, first: first, downbeat: downbeat)
    }
}
