import Foundation
import os

/// Plans a blend on the bar or beat, varispeeding the outgoing item to a near tempo and keeping two voices apart, and
/// mixes it by trading bass, sweeping filters or echoing out
enum Automix {
    /// The outgoing item's end analysed, room for the longest blend and its varispeed, and the music before it, which
    /// sets its loud level
    static let tailSeconds = 20.0
    /// The incoming item's start analysed, for its build and its beats
    static let introSeconds = maxSeconds
    static let minSeconds = 3.0
    static let maxSeconds = 12.0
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
    /// The furthest the two items' beats may drift apart over a blend, in beats
    private static let maxDrift = 0.1
    /// Blends of this many bars are the likeliest a DJ plays
    private static let phraseBars: [Double] = [4, 8]
    /// Beats to a bar
    static let barBeats = 4.0
    /// The longest phrase a blend aims at where either song's singing is unknown, in seconds, so voices overlap little
    private static let unsungPhraseSeconds = 8.5
    /// The least a tempo change takes, in seconds, in whole bars of at least two where there are bars
    static let rampSeconds = 4.0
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
        /// Frames before the item first sounds near its loudest
        fileprivate let build: Double
        /// Its last second comes near its loud level
        fileprivate let endsLoud: Bool

        /// From the smoothed loudness at each hop in dB, summed up small enough to keep
        fileprivate init(frames: Int, hop: Int, level: [Float], beats: Beats?, bass: Bool, voice: Voice?, tone: Tone?) {
            // The level's 90th percentile, the item at its loud, not a peak
            let loud = level.isEmpty ? 0 : level.sorted()[level.count * 9 / 10]
            let quiet = level.reduce(-Float.greatestFiniteMagnitude, max) - quietDB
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

        /// `seed` is the beat model's grid in frames from the meter's first, taken as it is with its bar or none, the
        /// voice and tone kept with it
        func analysis(frames: Int, seed: Beats?, voice: Voice?, tone: Tone?) -> Analysis {
            let frames = min(frames, self.frames)
            let hops = frames / hop
            return Analysis(
                frames: frames, hop: hop, level: smooth(all, hops),
                // Strictly, so silence carries none
                beats: seed ?? onsetBeats(hops), bass: low[hops] > bassShare * all[hops], voice: voice, tone: tone
            )
        }

        /// The beat in the first `hops` from the onsets alone, the bar from the bass
        private func onsetBeats(_ hops: Int) -> Beats? {
            // Where the bass's, highs' and whole's capped rises step up, as each stays flat while its hit is recent,
            // the bass's uncapped mark the downbeats
            var last: Float = 0
            var (onsets, hits) = ([Float](), [Float]())
            onsets.reserveCapacity(hops)
            hits.reserveCapacity(hops)
            for i in 0..<hops {
                let bass = Automix.rise(low, i)
                let rise = Automix.rise(all, i).bels + bass.bels + Automix.rise(high, i).bels
                onsets.append(max(rise - last, 0))
                hits.append(bass.energy)
                last = rise
            }
            let h = Double(hop)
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

    /// The tail from `start` on played by the curve, so the blend is at the incoming item's tempo
    typealias Warp = (start: Int, curve: Varispeed)

    /// A planned blend over the tail's last `frames`, counted at the incoming item's speed, mixed in `style`
    struct Mix {
        let frames: Int
        let warp: Warp?
        let style: Style
    }

    /// Blend lengths `step` apart through `at`
    fileprivate struct Lengths {
        let at: Double
        let step: Double

        func within(_ shortest: Double, _ longest: Double) -> [Double] {
            let k = { ($0 - at) / step }
            return stride(from: k(shortest).rounded(.up), through: k(longest).rounded(.down), by: 1).map { at + $0 * step }
        }
    }

    /// How the outgoing item's beat is met, its tail at `speed` after a `ramp` of song frames, and the blends up to
    /// `longest` on the beat, or on the bar
    struct Sync {
        fileprivate let speed: Double
        fileprivate let ramp: Double
        fileprivate let longest: Double
        fileprivate let beats: Lengths
        /// The bar lengths, and the incoming item's first downbeat, which they reach
        fileprivate let bars: (lengths: Lengths, first: Double)?

        /// Both ways to meet the beat for `plan` to rank, as is while drift stays under `maxDrift`, and varispeeded to the
        /// incoming's period folded to its own within `Varispeed.most`, its taps reaching back no further than `reach`
        fileprivate static func ways(out: Beats, next: Beats, end: Double, reach: Double, longest: Double, rate: Double) -> [Sync] {
            let period = fold(next.period, to: out.period)
            let (drift, speed) = (abs(1 / out.period - 1 / period), out.period / period)
            let asIs = Sync(out: out, next: next, end: end, speed: 1, ramp: 0, longest: min(longest, maxDrift / drift))
            guard abs(speed - 1) <= Varispeed.most else { return [asIs] }
            let bar = barBeats * out.period
            let ramp = out.downbeat == nil ? rampSeconds * rate : max((rampSeconds * rate / bar).rounded(.up), 2) * bar
            return [asIs, Sync(out: out, next: next, end: end, speed: speed, ramp: ramp, longest: min(longest, (reach - ramp) / speed))]
        }

        init(out: Beats, next: Beats, end: Double, speed: Double, ramp: Double, longest: Double) {
            // An outgoing beat at `o` lies `(end - o) / speed` before the end once played at speed, so a blend that
            // long, plus `n`, lands one on it
            func lengths(_ o: Double, _ n: Double, _ step: Double) -> Lengths {
                Lengths(at: (end - o) / speed + n, step: step / speed)
            }
            self.speed = speed
            self.ramp = ramp
            self.longest = longest
            beats = lengths(out.first, next.first, out.period)
            bars = out.downbeat.flatMap { o in next.downbeat.map { n in (lengths(o, n, barBeats * out.period), n) } }
        }

        /// Where a blend lands, as the log tells it
        enum Landing: String {
            case beat = "on the beat"
            case bar = "on the bar"
            case phrase = "a phrase on the bar"
        }

        /// The blend nearest `want` within the singing, on the bar where there are bars aiming at the longest phrase
        /// that fits, aimed no further than `unsung` where singing is unknown or keys apart, none if detuned, else on the beat
        func pick(shortest: Double, sung: Double, unsung: Double, want: Double, keys: Harmony) -> (length: Double, landing: Landing)? {
            let longest = min(sung, self.longest)
            let phrasing = keys != .detuned
            func nearest(_ lengths: Lengths, _ shortest: Double, want: Double, phrase: Bool) -> Double? {
                func cost(_ length: Double) -> Double {
                    let phrased = phrase && phraseBars.contains((length / lengths.step).rounded())
                    return abs(length - want) - (phrased ? lengths.step / 2 : 0)
                }
                return lengths.within(shortest, longest).min { cost($0) < cost($1) }
            }
            if let (bars, first) = bars {
                // A whole phrase is heard as a mix rather than a fade
                let most = sung.isFinite && keys != .apart ? longest : min(longest, unsung)
                let phrase = phrasing ? (phraseBars.last { $0 * bars.step <= most }.map { $0 * bars.step } ?? 0) : 0
                // Reaching the incoming item's first downbeat, so a bar really meets
                if let length = nearest(bars, max(shortest, first), want: max(want, phrase), phrase: phrasing) {
                    return (length, phrase > 0 && (length / bars.step).rounded() * bars.step >= phrase ? .phrase : .bar)
                }
            }
            return nearest(beats, shortest, want: want, phrase: false).map { ($0, .beat) }
        }

        /// Where the tail's varispeed starts for a blend of `length`, and its curve
        fileprivate func warp(end: Double, length: Double) -> Warp? {
            guard ramp > 0 else { return nil }
            let curve = Varispeed(ramp: (ramp * 2 / (1 + speed)).rounded(), speed: speed)
            let start = end - speed * length - curve.songFrames(curve.ramp)
            return (Int(max(start.rounded(), 0)), curve)
        }
    }

    /// Blends over the outgoing's fade-out or the incoming's build within `room` frames, on the bar or beat where both
    /// have one, else echoed out, swept or blended, short of where their singing meets, briefly where their keys are detuned
    static func plan(tail: Analysis, intro: Analysis, rate: Double, room: Int, voices: Voices) -> Mix {
        let end = Double(tail.frames)
        // An item shorter than its window is blended over half of it at most
        let half = { (frames: Double, seconds: Double) in frames < seconds * rate ? frames / 2 : .infinity }
        let longest = min(maxSeconds * rate, Double(room), half(end, tailSeconds), half(Double(intro.frames), introSeconds))
        let shortest = min(minSeconds * rate, longest)
        let outro = tail.outro
        // Detuned keys are heard together as briefly as still lands, though a fade out is kept
        let aim = { (heard: Harmony) in min(max(outro, heard == .detuned ? 0 : intro.build, shortest), longest) }
        let sung = { (speed: Double) in voices.longest(speed: speed, rate: rate) ?? .infinity }
        let blend = { (length: Double) in Style.blend(trade: tail.bass && intro.bass ? trade(intro, length, rate) : nil) }
        let both = tail.beats.flatMap { out in intro.beats.map { (out, $0) } }
        let (from, to) = (tail.tone?.key, intro.tone?.key)
        let keys = { (speed: Double) in harmony(out: from, next: to, speed: speed) }
        let synced = both.flatMap { out, next in
            // The varispeed's taps reach back from its start, which must be yet to play
            let picks = Sync.ways(
                out: out, next: next, end: end,
                reach: min(end, Double(room) - Double(Varispeed.reach)), longest: longest, rate: rate
            ).compactMap { way in
                let heard = keys(way.speed)
                return way.pick(shortest: shortest, sung: sung(way.speed), unsung: unsungPhraseSeconds * rate, want: aim(heard), keys: heard)
                    .map { (way, $0, heard) }
            }
            // As is, unless only the varispeed keeps the keys nearer or reaches a phrase
            let rank = { (heard: Harmony, landing: Sync.Landing) in (heard == .detuned ? 2 : heard == .apart ? 1 : 0, landing == .phrase ? 0 : 1) }
            return picks.min { rank($0.2, $0.1.landing) < rank($1.2, $1.1.landing) }
        }
        let atOne = keys(1)
        let (length, style, warp, how, heard): (Double, Style, Warp?, String, Harmony)
        if let (way, (found, landing), harmony) = synced {
            (length, style, warp, how, heard) = (found, blend(found), way.warp(end: end, length: found), landing.rawValue, harmony)
        } else if let (found, beat) = tail.echo(longest: longest), found <= sung(1) {
            (length, style, warp, how, heard) = (found, .echo(beat: Int(beat.rounded())), nil, "echoed out", atOne)
        } else if shortest <= sung(1) {
            let found = min(aim(atOne), sung(1))
            (length, style, warp, how, heard) = (found, both == nil ? blend(found) : .sweep(skew: false), nil, "not aligned", atOne)
        } else {
            (length, style, warp, how, heard) = (shortest, .sweep(skew: true), nil, "sung over", atOne)
        }
        let bpm = { (beats: Beats?) in
            beats.map { (60 * rate / $0.period).formatted(.number.precision(.fractionLength(1))) + ($0.downbeat == nil ? "" : " in bars") } ?? "no"
        }
        Logger.audio.debug(
            "Automix: \(length / rate, format: .fixed(precision: 1)) s blend, \(bpm(tail.beats), privacy: .public) BPM into \(bpm(intro.beats), privacy: .public) BPM, \(how, privacy: .public), speed \(warp?.curve.speed ?? 1, format: .fixed(precision: 3)), \(Tone.name(from), privacy: .public) into \(Tone.name(to), privacy: .public) \(String(describing: heard), privacy: .public)"
        )
        return Mix(frames: Int(length), warp: warp, style: style)
    }

    /// The bass trade over half a beat, ending on the incoming item's bar line nearest midway, or its beat
    private static func trade(_ intro: Analysis, _ length: Double, _ rate: Double) -> (at: Int, length: Int) {
        var tradeLength = tradeSeconds * rate
        var tradeEnd = (length + tradeLength) / 2
        if let beats = intro.beats {
            let (first, step) = beats.downbeat.map { ($0, barBeats * beats.period) } ?? (beats.first, beats.period)
            let k = max(((length / 2 - first) / step).rounded(), 0)
            (tradeLength, tradeEnd) = (beats.period / 2, first + k * step)
        }
        tradeLength = min(tradeLength, length)
        return (Int(min(max(tradeEnd - tradeLength, 0), length - tradeLength)), max(Int(tradeLength), 1))
    }

    /// `period` halved or doubled to within `to`'s range, as an item in double time still lands on every other beat
    static func fold(_ period: Double, to: Double) -> Double {
        var period = period
        while period > to * 1.5 { period /= 2 }
        while period < to * 0.75 { period *= 2 }
        return period
    }
}
