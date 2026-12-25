import Accelerate
import Foundation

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
    /// The widest folded tempo gap met on the clock, as a ratio less 1, the stretch's own 30 percent
    static let maxGap = 0.3
    /// Synced blends are whole phrases of these many bars, longest first
    private static let phrases = [16, 8, 4]
    /// Bars of the clock before the ramp and after it, at most
    private static let leadBars = 4, settleBars = 2
    /// The ramp's steepest in BPM per bar, the steeper one where no gentle one fits a phrase, then the steepest, tried
    /// only where no gentler blend fits on the bar or the beat
    private static let slope = 2.5, steepSlope = 5.0, rescueSlope = 10.0
    /// How far off its own speed a voice sung over half gain may run, as a ratio, the stretch smears a singer past it
    private static let sungStretch = 0.2
    /// The most bars a blend runs where either song's singing is unknown or the keys are apart with no bass trade to hold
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
    struct Beats: Codable, Equatable, Sendable {
        /// A tracker can answer without finding a steady beat. Remember which grid actually survived.
        enum Source: Int, Codable, Sendable {
            case onsets, music, beatThis
        }

        let period: Double
        let first: Double
        let downbeat: Double?
        var source: Source = .onsets

        /// Borrow a missing bar from the other model only if both clocks agree across the window.
        func combining(_ previous: Beats?, frames: Int) -> Beats {
            guard let previous else { return self }
            if source == previous.source, period == previous.period, first == previous.first, downbeat == nil {
                return previous
            }
            let (best, other) = source.rawValue >= previous.source.rawValue ? (self, previous) : (previous, self)
            guard best.source == .beatThis, best.downbeat == nil, other.source == .music, let bar = other.downbeat else { return best }
            let folded = Automix.fold(other.period, to: best.period)
            // Never fold a faster double-time bar grid up onto a slower bar grid (beat 1 vs 3 is ambiguous).
            guard folded <= other.period * 1.5 else { return best }
            let drift = abs(1 / best.period - 1 / folded) * Double(frames)
            let offset = (bar - best.first) / best.period
            let nearest = offset.rounded()
            guard abs(offset - nearest) + drift <= maxDrift else { return best }
            let phase = nearest.truncatingRemainder(dividingBy: barBeats)
            return Beats(period: best.period, first: best.first, downbeat: best.first + (phase < 0 ? phase + barBeats : phase) * best.period, source: best.source)
        }
    }

    static func needsRhythm(_ grid: Beats?) -> Bool {
        grid?.source != .beatThis || grid?.downbeat == nil
    }

    /// What a blend is planned on, from one item's frames
    struct Analysis: Codable, Equatable, Sendable {
        let frames: Int
        var beats: Beats?
        /// Bass is a good share of it, for trading
        let bass: Bool
        /// Where it is sung and its tonal evidence, nil unknown
        var voice: Voice?
        var tone: Tone?
        var cues: MusicCues?
        var energy: Data?
        /// The level the envelope is relative to, before playback normalisation.
        var loudDB: Float?
        /// Frames the item fades out over, from an end `fadedDB` under its loud level back to where its level last
        /// held or last swelled, 0 for an ending that stops or holds a softer level to the end
        let outro: Double
        /// Frames before the item first sounds near the loudest of its first `shortIntroSeconds`, as before the windows
        /// grew, so a build later than an unsynced blend runs is not waited for
        let build: Double
        /// Its last second comes near its loud level
        fileprivate let endsLoud: Bool

        /// Cap on saved frame counts so scaling across sample rates can't overflow Int
        fileprivate static let maxFrames = 100_000_000
        static let empty = Analysis(frames: 0, beats: nil, bass: false, voice: nil, tone: nil, outro: 0, build: 0, endsLoud: false)

        /// Frame counts and positions scaled by `ratio`, for matching an item at another sample rate
        func scaled(by ratio: Double) -> Analysis {
            guard ratio > 0, ratio.isFinite else { return self }
            let scaledFrames = Int(min(max((Double(frames) * ratio).rounded(), 0), Double(Self.maxFrames)))
            let limit = Double(scaledFrames)
            let scaledBeats = beats.flatMap { b -> Beats? in
                let period = b.period * ratio
                let first = b.first * ratio
                let downbeat = b.downbeat.map { $0 * ratio }
                guard period > 0, period.isFinite, first.isFinite, downbeat?.isFinite != false else { return nil }
                return Beats(period: period, first: first, downbeat: downbeat, source: b.source)
            }
            let scaledVoice: Voice? = voice.map {
                if case .sung(let first, let last) = $0 {
                    .sung(first: min(max(first * ratio, 0), limit), last: min(max(last * ratio, 0), limit))
                } else {
                    .unsung
                }
            }
            return Analysis(
                frames: scaledFrames, beats: scaledBeats, bass: bass, voice: scaledVoice,
                tone: tone, cues: cues, energy: scaledFrames > 0 ? energy : nil, loudDB: scaledFrames > 0 ? loudDB : nil,
                outro: min(max(outro * ratio, 0), limit), build: min(max(build * ratio, 0), limit), endsLoud: endsLoud
            )
        }

        private static func fadeOut(_ level: [Float], loud: Float, hop: Int) -> Double {
            guard let end = level.last, end <= loud - fadedDB else { return 0 }
            let second = hopsPerSecond
            let count = level.count / second
            guard count >= heldSeconds else { return 0 }
            // Each second's peak, the last first
            let peaks = level.withUnsafeBufferPointer { ptr -> [Float] in
                guard let base = ptr.baseAddress else { return [] }
                return [Float](unsafeUninitializedCapacity: count) { dst, initialized in
                    guard let out = dst.baseAddress else { return }
                    for i in 0..<count {
                        vDSP_maxv(base + level.count - (i + 1) * second, 1, out + i, vDSP_Length(second))
                    }
                    initialized = count
                }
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
        func echo(longest: Double, rate: Double) -> (length: Double, beat: Double)? {
            guard rate > 0, rate.isFinite, outro == 0, endsLoud, let beats,
                  Automix.sanePeriod(rate: rate).contains(beats.period) else { return nil }
            let end = Double(frames)
            let target = min(echoBeats * beats.period, longest)
            let k = max(((end - target - beats.first) / beats.period).rounded(.up), 0)
            let length = end - beats.first - k * beats.period
            // At least the dry first beat and one repeat, shorter cuts off with no echo
            return length >= 2 * beats.period && length <= longest ? (length, beats.period) : nil
        }

        /// How much of its end lies `fadedDB` or more under its loud level, in frames
        var fadedEnd: Double { quietEdge(below: -Double(fadedDB)) }
    }

    /// Measures each hop's energy as frames are decoded, so no samples are kept
    struct Meter {
        /// Filter coefficients are shared across copies; each meter keeps its own delays.
        private final class BandSetups: @unchecked Sendable {
            let low: vDSP_biquad_Setup
            let high: vDSP_biquad_Setup

            init?(rate: Double) {
                func make(_ hz: Double) -> vDSP_biquad_Setup? {
                    let c = Double(Lows.pole(hz: hz, rate: rate))
                    return vDSP_biquad_CreateSetup([c, 0, 0, c - 1, 0, c, 0, 0, c - 1, 0], 2)
                }
                guard let low = make(bassHz) else { return nil }
                guard let high = make(highHz) else {
                    vDSP_biquad_DestroySetup(low)
                    return nil
                }
                (self.low, self.high) = (low, high)
            }

            deinit {
                vDSP_biquad_DestroySetup(low)
                vDSP_biquad_DestroySetup(high)
            }
        }

        // Only the two common rates persist. Unusual file rates expire with their last meter.
        private static let bands44100 = BandSetups(rate: 44_100)
        private static let bands48000 = BandSetups(rate: 48_000)

        /// Keeps each batch around 16 KiB so it fits in L1 cache without huge scratch buffers
        private static let maxBatchSamples = 4_096

        private let rate: Double
        private let hop: Int
        private let invHop: Float
        private let setups: BandSetups?
        private(set) var frames = 0
        /// Value-typed delay buffers (2 * 2 + 2 = 6 floats each) so copying a meter never shares filter state
        private var lowDelay: (Float, Float, Float, Float, Float, Float) = (0, 0, 0, 0, 0, 0)
        private var highDelay: (Float, Float, Float, Float, Float, Float) = (0, 0, 0, 0, 0, 0)
        /// Running sums of each hop's energy, whole, bass and highs, so a stretch's mean is two lookups, in Double so
        /// a quiet stretch after a loud one keeps its precision
        private var all: [Double] = [0]
        private var low: [Double] = [0]
        private var high: [Double] = [0]
        /// Buffers partial hops so `vDSP_svesq` reduces identical hop-sized blocks regardless of chunking
        private var pending: [Float]
        /// Reusable batch filter buffer so decoded chunks run one `vDSP_biquad` pass instead of one per hop
        private var scratch: [Float] = []
        private var inHop = 0

        init(rate: Double, frames capacity: Int) {
            self.rate = rate
            hop = max(Int(rate) / hopsPerSecond, 1)
            invHop = 1 / Float(hop)
            setups = switch rate {
            case 44_100: Self.bands44100
            case 48_000: Self.bands48000
            default: BandSetups(rate: rate)
            }
            pending = [Float](repeating: 0, count: hop)
            all.reserveCapacity(capacity / hop + 1)
            low.reserveCapacity(capacity / hop + 1)
            high.reserveCapacity(capacity / hop + 1)
        }

        private static func flush(_ delay: UnsafeMutablePointer<Float>) {
            let limit = Automix.denormal
            for i in 0..<6 {
                let v = abs(delay[i])
                if !(v >= limit && v < .infinity) { delay[i] = 0 }
            }
        }

        /// Feeds pre-mixed mono samples so `Track.Meters` only downmixes each decoded chunk once
        mutating func add(mono: UnsafePointer<Float>, count: Int) {
            guard count > 0 else { return }
            let hop = self.hop
            if inHop + count < hop {
                pending.withUnsafeMutableBufferPointer { dst in
                    guard let base = dst.baseAddress else { return }
                    (base + inHop).update(from: mono, count: count)
                }
                inHop += count
                frames += count
                return
            }
            let maxBatchHops = max(Self.maxBatchSamples / hop, 1)
            let batchCap = min(maxBatchHops, (inHop + count) / hop) * hop
            if scratch.count < batchCap {
                scratch = [Float](repeating: 0, count: batchCap)
            }
            var (lowDelay, highDelay, inHop) = (self.lowDelay, self.highDelay, self.inHop)
            let (invHop, setups) = (self.invHop, self.setups)
            let n = vDSP_Length(hop)
            var all = self.all
            var low = self.low
            var high = self.high
            // Move arrays out of `self` during the batch so COW never copies and exclusivity stays local
            (self.all, self.low, self.high) = ([], [], [])
            let needed = all.count + (inHop + count) / hop
            if all.capacity < needed {
                all.reserveCapacity(needed)
                low.reserveCapacity(needed)
                high.reserveCapacity(needed)
            }
            scratch.withUnsafeMutableBufferPointer { scratchBuf in
                guard let buf = scratchBuf.baseAddress else { return }
                withUnsafeMutablePointer(to: &lowDelay) { lowRaw in
                    withUnsafeMutablePointer(to: &highDelay) { highRaw in
                        lowRaw.withMemoryRebound(to: Float.self, capacity: 6) { lowPtr in
                            highRaw.withMemoryRebound(to: Float.self, capacity: 6) { highPtr in
                                func processBatch(_ src: UnsafePointer<Float>, hops batchHops: Int) {
                                    @inline(__always)
                                    func accumulate(_ data: UnsafePointer<Float>, into target: inout [Double]) {
                                        var sum = target[target.count - 1]
                                        for h in 0..<batchHops {
                                            var energy: Float = 0
                                            vDSP_svesq(data + h * hop, 1, &energy, n)
                                            if energy.isFinite { sum += Double(energy * invHop) }
                                            target.append(sum)
                                        }
                                    }
                                    let samples = vDSP_Length(batchHops * hop)
                                    accumulate(src, into: &all)
                                    // A failed setup only silences the bands, so level and hop indices stay whole
                                    if let setups {
                                        vDSP_biquad(setups.low, lowPtr, src, 1, buf, 1, samples)
                                        Self.flush(lowPtr)
                                        accumulate(buf, into: &low)
                                        vDSP_biquad(setups.high, highPtr, src, 1, buf, 1, samples)
                                        Self.flush(highPtr)
                                        // vDSP_vsub(B, A, C) sets C = A - B, so buf becomes src minus its low-pass, the highs
                                        vDSP_vsub(buf, 1, src, 1, buf, 1, samples)
                                        accumulate(buf, into: &high)
                                    } else {
                                        low.append(contentsOf: repeatElement(low[low.count - 1], count: batchHops))
                                        high.append(contentsOf: repeatElement(high[high.count - 1], count: batchHops))
                                    }
                                }

                                var done = 0
                                if inHop > 0 {
                                    let run = hop - inHop
                                    pending.withUnsafeMutableBufferPointer { dst in
                                        guard let base = dst.baseAddress else { return }
                                        (base + inHop).update(from: mono, count: run)
                                        processBatch(UnsafePointer(base), hops: 1)
                                    }
                                    done += run
                                    inHop = 0
                                }
                                while count - done >= hop {
                                    let batchHops = min((count - done) / hop, maxBatchHops)
                                    processBatch(mono + done, hops: batchHops)
                                    done += batchHops * hop
                                }
                                let remaining = count - done
                                if remaining > 0 {
                                    pending.withUnsafeMutableBufferPointer { dst in
                                        guard let base = dst.baseAddress else { return }
                                        base.update(from: mono + done, count: remaining)
                                    }
                                    inHop = remaining
                                }
                            }
                        }
                    }
                }
            }
            (self.all, self.low, self.high) = (all, low, high)
            (self.lowDelay, self.highDelay, self.inHop) = (lowDelay, highDelay, inHop)
            frames += count
        }

        /// Upgrade an older window only when a new beat scan already measured it.
        func energy(frames: Int) -> (cells: Data, loudDB: Float)? {
            Analysis.envelope(smooth(all, min(frames, self.frames) / hop))
        }

        /// `seed` is the beat model's grid in frames from the meter's first, kept with its bar or none, the voice and
        /// tone kept with it
        func analysis(frames: Int, seed: Beats?, voice: Voice?, tone: Tone?, phased: Bool = false) -> Analysis {
            let frames = min(frames, self.frames)
            let hops = frames / hop
            return Analysis(
                frames: frames, hop: hop, level: smooth(all, hops),
                // Strictly, so silence carries none
                beats: phased && seed != nil ? seed : beats(frames: frames, seed: seed),
                bass: low[hops] > bassShare * all[hops], voice: voice, tone: tone
            )
        }

        /// The beat in the first `hops`, the seed's moved onto the onsets else theirs alone with the bar from the bass
        func beats(frames: Int, seed: Beats?, seedRate: Double? = nil) -> Beats? {
            let hops = min(frames, self.frames) / hop
            let (onsets, hits) = Automix.onsetsAndHits(all: all, low: low, high: high, hops: hops, collectHits: seed == nil)
            if let seed {
                // A late meter may use resampled audio while the grid stays in native frames.
                let h = seedRate.map { Double(hop) * ($0 / rate) } ?? Double(hop)
                let moved = Automix.phased(onsets, (seed.period / h, seed.first / h)).map { $0.anchor * h - seed.first } ?? 0
                return Beats(period: seed.period, beat: seed.first + moved, downbeat: seed.downbeat.map { $0 + moved }, source: seed.source)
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
            return handover(tail: tail, intro: intro, rate: rate, voices: voices, heard: heard, longest: longest, gainRatio: gainRatio)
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
        guard rate > 0, rate.isFinite, let out = tail.beats, let next = intro.beats else { return nil }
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
        guard rate > 0, rate.isFinite, let beats = intro.beats, sanePeriod(rate: rate).contains(beats.period) else {
            let tradeLength = tradeSeconds * rate
            return trade(ending: (length + tradeLength) / 2, over: tradeLength, frames: length)
        }
        let (first, step) = beats.downbeat.map { ($0, barBeats * beats.period) } ?? (beats.first, beats.period)
        let k = max(((length / 2 - first) / step).rounded(), 0)
        return trade(ending: first + k * step, over: beats.period / 2, frames: length)
    }

    /// A bass trade over `length` frames ending at `end`, kept within a blend of `frames`
    private static func trade(ending end: Double, over length: Double, frames: Double) -> (at: Int, length: Int) {
        let safeFrames = frames.isFinite ? max(frames, 0) : 0
        let safeLength = length.isFinite ? min(max(length, 0), safeFrames) : 0
        let safeEnd = end.isFinite ? end : safeFrames / 2
        return (Int(min(max(safeEnd - safeLength, 0), safeFrames - safeLength)), max(Int(safeLength), 1))
    }

    /// An item shorter than `seconds` is blended over half of it at most
    private static func half(_ frames: Double, _ seconds: Double, _ rate: Double) -> Double {
        frames < seconds * rate ? frames / 2 : .infinity
    }

    static func sanePeriod(rate: Double) -> ClosedRange<Double> {
        (60 * rate / 600)...(60 * rate / 15)
    }

    /// `period` halved or doubled to the octave nearest `to` on a log scale, as an item in double time still lands on
    /// every other beat
    static func fold(_ period: Double, to: Double) -> Double {
        guard period > 0, to > 0, period.isFinite, to.isFinite else { return period }
        var period = period
        let high = to * 2.0.squareRoot()
        let low = to / 2.0.squareRoot()
        while period > high { period /= 2 }
        while period < low, period <= Double.greatestFiniteMagnitude / 2 { period *= 2 }
        return period
    }
}

extension Automix.Analysis {
    private static let maxCells = 120

    var hasEnergy: Bool { energy != nil }

    var energyInterval: Double {
        guard let energy, !energy.isEmpty else { return 0 }
        return Double(frames) / Double(energy.count)
    }

    private static let silenceDB = 20 * log10(Crossfade.silence)

    /// Sample the existing half-second smoothing every quarter second. All positions stay relative to the window.
    fileprivate static func envelope(_ level: [Float], loud measured: Float? = nil) -> (cells: Data, loudDB: Float)? {
        guard !level.isEmpty else { return nil }
        let loud = measured ?? loudLevel(level)
        guard loud.isFinite, loud > silenceDB else { return nil }
        let width = Automix.hopsPerSecond / 4
        let count = min(maxCells, (level.count + width - 1) / width)
        var cells = Data(capacity: count)
        for i in 0..<count {
            let centre = (2 * i + 1) * level.count / (2 * count)
            let delta = level[centre] - loud
            guard delta.isFinite else { return nil }
            cells.append(UInt8(min(max((delta + 100) * 2, 0), Float(UInt8.max)).rounded()))
        }
        return (cells, loud)
    }

    /// From the smoothed loudness at each hop in dB, summed up small enough to keep
    fileprivate init(frames: Int, hop: Int, level: [Float], beats: Automix.Beats?, bass: Bool, voice: Automix.Voice?, tone: Automix.Tone?) {
        // The level's 90th percentile, the item at its loud, not a peak
        let loud = Self.loudLevel(level)
        let envelope = Self.envelope(level, loud: loud)
        let introLimit = min(level.count, Int(Automix.shortIntroSeconds) * Automix.hopsPerSecond)
        var introPeak = -Float.greatestFiniteMagnitude
        if introLimit > 0 {
            level.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress { vDSP_maxv(base, 1, &introPeak, vDSP_Length(introLimit)) }
            }
        }
        let quiet = introPeak - Automix.quietDB
        self.init(
            frames: frames, beats: beats, bass: bass, voice: voice, tone: tone, energy: envelope?.cells, loudDB: envelope?.loudDB,
            outro: Self.fadeOut(level, loud: loud, hop: hop),
            build: level.firstIndex { $0 >= quiet }.map { Double($0 * hop) } ?? Double(frames),
            endsLoud: level[max(level.count - Automix.hopsPerSecond, 0)...].contains { $0 >= loud - Automix.hardDB }
        )
    }

    /// 3-way quickselect, finding the percentile in linear time even on flat silent stretches
    private static func loudLevel(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        let target = values.count * 9 / 10
        var a = values
        var (low, high) = (0, a.count - 1)
        while low < high {
            let pivot = a[(low + high) >> 1]
            var (lt, i, gt) = (low, low, high)
            while i <= gt {
                let v = a[i]
                if v < pivot {
                    a.swapAt(lt, i)
                    lt += 1
                    i += 1
                } else if v > pivot {
                    a.swapAt(i, gt)
                    gt -= 1
                } else {
                    i += 1
                }
            }
            if target < lt {
                high = lt - 1
            } else if target > gt {
                low = gt + 1
            } else {
                return pivot
            }
        }
        return a[low]
    }

    /// Kept on disk, so corrupt frame counts or non-finite spans are rejected before planning can trap
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let frames = try values.decode(Int.self, forKey: .frames)
        let beats = try values.decodeIfPresent(Automix.Beats.self, forKey: .beats)
        let bass = try values.decode(Bool.self, forKey: .bass)
        let voice = try values.decodeIfPresent(Automix.Voice.self, forKey: .voice)
        let tone = try values.decodeIfPresent(Automix.Tone.self, forKey: .tone)
        let cues = try values.decodeIfPresent(MusicCues.self, forKey: .cues)
        let energy = try values.decodeIfPresent(Data.self, forKey: .energy)
        let loudDB = try values.decodeIfPresent(Float.self, forKey: .loudDB)
        if let energy, frames <= 0 || !(1...Self.maxCells).contains(energy.count) {
            throw DecodingError.dataCorruptedError(forKey: .energy, in: values, debugDescription: "Energy envelope")
        }
        let outro = try values.decode(Double.self, forKey: .outro)
        let build = try values.decode(Double.self, forKey: .build)
        let endsLoud = try values.decode(Bool.self, forKey: .endsLoud)
        let validVoice: Bool = switch voice {
        case nil, .unsung: true
        case .sung(let first, let last): first.isFinite && last.isFinite && first >= 0 && last >= first
        }
        guard (0...Self.maxFrames).contains(frames), outro.isFinite, outro >= 0, build.isFinite, build >= 0, validVoice else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Analysis"))
        }
        self.init(
            frames: frames, beats: beats, bass: bass, voice: voice, tone: tone, cues: cues, energy: energy,
            loudDB: energy == nil ? nil : loudDB.flatMap { (-120...24).contains($0) ? $0 : nil },
            outro: outro, build: build, endsLoud: endsLoud
        )
    }
}

extension Automix.Beats {
    /// From any `beat`, counted back to its first at or past 0, and any `downbeat` on it, to its first bar's
    init(period: Double, beat: Double, downbeat: Double?, source: Source = .onsets) {
        let (_, first) = Automix.firstBeat((period, beat))
        let bar = downbeat.flatMap { Int(exactly: (($0 - first) / period).rounded()) }
        self.init(period: period, first: first, downbeat: bar.map { first + Double(($0 % 4 + 4) % 4) * period }, source: source)
    }

    /// Kept on disk, so one with a period no clock counts is dropped rather than hang `fold` or trap
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let period = try values.decode(Double.self, forKey: .period)
        let first = try values.decode(Double.self, forKey: .first)
        let downbeat = try values.decodeIfPresent(Double.self, forKey: .downbeat)
        let bound = Double(Automix.Analysis.maxFrames)
        guard period > 0, period <= bound, first >= 0, first <= bound,
              downbeat.map({ $0.isFinite && $0 >= 0 && $0 <= bound }) ?? true
        else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Beats"))
        }
        self.init(period: period, first: first, downbeat: downbeat, source: try values.decodeIfPresent(Source.self, forKey: .source) ?? .onsets)
    }
}
