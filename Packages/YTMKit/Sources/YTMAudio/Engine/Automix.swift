import Accelerate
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
    struct Beats: Codable, Equatable, Sendable {
        let period: Double
        let first: Double
        let downbeat: Double?
    }

    /// What a blend is planned on, from one item's frames
    struct Analysis: Codable, Equatable, Sendable {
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

        /// Upper bound on persisted analysis frame counts so cross-rate scaling never overflows Int
        fileprivate static let maxFrames = 100_000_000

        /// Frame counts and positions scaled by `ratio`, for matching an item at another sample rate
        func scaled(by ratio: Double) -> Analysis {
            guard ratio > 0, ratio.isFinite else { return self }
            let scaledFrames = min(max(Int((Double(frames) * ratio).rounded()), 0), Self.maxFrames)
            let limit = Double(scaledFrames)
            let scaledBeats = beats.flatMap { b -> Beats? in
                let period = b.period * ratio
                let first = b.first * ratio
                let downbeat = b.downbeat.map { $0 * ratio }
                guard period > 0, period.isFinite, first.isFinite, downbeat?.isFinite != false else { return nil }
                return Beats(period: period, first: first, downbeat: downbeat)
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
                tone: tone, outro: min(max(outro * ratio, 0), limit), build: min(max(build * ratio, 0), limit), endsLoud: endsLoud
            )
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
            let target = min(echoBeats * beats.period, longest)
            let k = max(((end - target - beats.first) / beats.period).rounded(.up), 0)
            let length = end - beats.first - k * beats.period
            // At least the dry first beat and one repeat, shorter cuts off with no echo
            return length >= 2 * beats.period && length <= longest ? (length, beats.period) : nil
        }
    }

    /// Measures each hop's energy as frames are decoded, so no samples are kept
    struct Meter {
        /// Immutable cascaded 1-pole biquad setups cached per sample rate so copied meters share them without lifetime ownership
        private struct BandSetups: @unchecked Sendable {
            let low: vDSP_biquad_Setup
            let high: vDSP_biquad_Setup
        }

        private static let cachedSetups = OSAllocatedUnfairLock<[UInt64: BandSetups]>(initialState: [:])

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
        private var inHop = 0

        init(rate: Double, frames capacity: Int) {
            self.rate = rate
            hop = max(Int(rate) / hopsPerSecond, 1)
            invHop = 1 / Float(hop)
            setups = Self.sharedSetups(rate: rate)
            pending = [Float](repeating: 0, count: hop)
            all.reserveCapacity(capacity / hop + 1)
            low.reserveCapacity(capacity / hop + 1)
            high.reserveCapacity(capacity / hop + 1)
        }

        private static func sharedSetups(rate: Double) -> BandSetups? {
            cachedSetups.withLock { cache in
                let key = rate.bitPattern
                if let existing = cache[key] { return existing }
                let cLow = Double(Lows.pole(hz: bassHz, rate: rate))
                let cHigh = Double(Lows.pole(hz: highHz, rate: rate))
                // Each section is one of `Lows.step`'s one-pole stages, so the cascade equals it to within float rounding
                let lowCoeffs: [Double] = [cLow, 0, 0, cLow - 1, 0, cLow, 0, 0, cLow - 1, 0]
                let highCoeffs: [Double] = [cHigh, 0, 0, cHigh - 1, 0, cHigh, 0, 0, cHigh - 1, 0]
                guard let low = vDSP_biquad_CreateSetup(lowCoeffs, 2) else { return nil }
                guard let high = vDSP_biquad_CreateSetup(highCoeffs, 2) else {
                    vDSP_biquad_DestroySetup(low)
                    return nil
                }
                let made = BandSetups(low: low, high: high)
                cache[key] = made
                return made
            }
        }

        private static func flush(_ delay: UnsafeMutablePointer<Float>) {
            let limit = Automix.denormal
            if abs(delay[0]) < limit { delay[0] = 0 }
            if abs(delay[1]) < limit { delay[1] = 0 }
            if abs(delay[2]) < limit { delay[2] = 0 }
            if abs(delay[3]) < limit { delay[3] = 0 }
            if abs(delay[4]) < limit { delay[4] = 0 }
            if abs(delay[5]) < limit { delay[5] = 0 }
        }

        /// Feeds pre-mixed mono samples so `Track.Meters` only downmixes each decoded chunk once
        mutating func add(mono: UnsafePointer<Float>, count: Int) {
            guard count > 0 else { return }
            var (lowDelay, highDelay, inHop) = (self.lowDelay, self.highDelay, self.inHop)
            let (hop, invHop, setups) = (self.hop, self.invHop, self.setups)
            let n = vDSP_Length(hop)
            withUnsafeTemporaryAllocation(of: Float.self, capacity: hop) { scratch in
                guard let buf = scratch.baseAddress else { return }
                withUnsafeMutablePointer(to: &lowDelay) { lowRaw in
                    withUnsafeMutablePointer(to: &highDelay) { highRaw in
                        lowRaw.withMemoryRebound(to: Float.self, capacity: 6) { lowPtr in
                            highRaw.withMemoryRebound(to: Float.self, capacity: 6) { highPtr in
                                func consumeHop(_ src: UnsafePointer<Float>) {
                                    var (eAll, eLow, eHigh): (Float, Float, Float) = (0, 0, 0)
                                    vDSP_svesq(src, 1, &eAll, n)
                                    // A failed setup only silences the bands, so level and hop indices stay whole
                                    if let setups {
                                        vDSP_biquad(setups.low, lowPtr, src, 1, buf, 1, n)
                                        vDSP_svesq(buf, 1, &eLow, n)
                                        vDSP_biquad(setups.high, highPtr, src, 1, buf, 1, n)
                                        // vDSP_vsub(B, A, C) sets C = A - B, so buf becomes src minus its low-pass, the highs
                                        vDSP_vsub(buf, 1, src, 1, buf, 1, n)
                                        vDSP_svesq(buf, 1, &eHigh, n)
                                        Self.flush(lowPtr)
                                        Self.flush(highPtr)
                                    }
                                    all.append(all[all.count - 1] + Double(eAll * invHop))
                                    low.append(low[low.count - 1] + Double(eLow * invHop))
                                    high.append(high[high.count - 1] + Double(eHigh * invHop))
                                }

                                var done = 0
                                if inHop > 0 {
                                    let run = min(count, hop - inHop)
                                    pending.withUnsafeMutableBufferPointer { dst in
                                        guard let base = dst.baseAddress else { return }
                                        (base + inHop).update(from: mono, count: run)
                                    }
                                    done += run
                                    inHop += run
                                    if inHop == hop {
                                        pending.withUnsafeBufferPointer { src in
                                            guard let base = src.baseAddress else { return }
                                            consumeHop(base)
                                        }
                                        inHop = 0
                                    }
                                }
                                while count - done >= hop {
                                    consumeHop(mono + done)
                                    done += hop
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
            (self.lowDelay, self.highDelay, self.inHop) = (lowDelay, highDelay, inHop)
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
            let (onsets, hits) = Automix.onsetsAndHits(all: all, low: low, high: high, hops: hops, collectHits: seed == nil)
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
            let total = lead + ramp + settle
            shape = synced.stretched.map { stretched in
                let (po, pi) = (stretched.clock.outPeriod, stretched.clock.inPeriod)
                return String(format: "%d+%d+%d bars, speeds %.3f to %.3f", lead, ramp, settle, pi / po, po / pi)
            } ?? "\(total) \(total == 1 ? "bar" : "bars") as is"
        } else {
            let longest = max(min(
                maxSeconds * rate, Double(room), half(Double(tail.frames), shortTailSeconds, rate),
                half(Double(intro.frames), shortIntroSeconds, rate)
            ), 0)
            let shortest = min(minSeconds * rate, longest)
            let sung = voices.longest(rate: rate) ?? .infinity
            let length: Double
            if let (found, beat) = tail.echo(longest: min(longest, sung)) {
                (length, style, how) = (found, .echo(beat: Int(beat.rounded())), "echoed out")
            } else if shortest <= sung {
                let beatless = tail.beats == nil || intro.beats == nil
                // A beaten sweep runs over two bars up to 8 s rather than collapsing to 3 s when neither fades nor builds
                let sweepAim = beatless || heard == .detuned ? 0 : min(2 * barBeats * (tail.beats?.period ?? 0), 8 * rate)
                // Detuned keys are heard together as briefly as still lands, though a fade out is kept
                length = min(max(tail.outro, heard == .detuned ? 0 : intro.build, sweepAim, shortest), longest, sung)
                style = beatless ? .blend(trade: tail.bass && intro.bass ? trade(intro, length, rate) : nil) : .sweep(skew: false)
                how = "not aligned"
            } else {
                (length, style, how) = (shortest, .sweep(skew: true), "sung over")
            }
            (frames, decks, shape) = (Int(length), nil, "unsynced")
            start = tail.frames - frames
        }
        Logger.audio.debug(
            "\(Double(frames) / rate, format: .fixed(precision: 1)) s \(Self.planSummary(style: style, tail: tail.beats, intro: intro.beats, how: how, shape: shape, from: from, to: to, heard: heard, room: room, voices: voices, rate: rate), privacy: .public)"
        )
        return Mix(frames: frames, start: start, decks: decks, style: style)
    }

    /// Built only when debug logging is active, keeping Release blends free of locale number formatting
    private static func planSummary(
        style: Style, tail: Beats?, intro: Beats?, how: String, shape: String,
        from: Tone.Key?, to: Tone.Key?, heard: Harmony, room: Int, voices: Voices, rate: Double
    ) -> String {
        let tempoText = { (period: Double) in (60 * rate / period).formatted(.number.precision(.fractionLength(1))) }
        let bpm = { (beats: Beats?, folded: Double?) -> String in
            guard let beats else { return "no" }
            let extra = folded.map { abs($0 - beats.period) > 1e-6 ? " (\(tempoText($0)))" : "" } ?? ""
            return tempoText(beats.period) + extra + (beats.downbeat == nil ? "" : " in bars")
        }
        let foldedIn = tail.flatMap { out in intro.map { fold($0.period, to: out.period) } }
        let mixed = switch style {
        case .blend(let trade): trade == nil ? "blend" : "blend, bass traded"
        case .sweep(let skew): skew ? "skewed sweep" : "sweep"
        case .echo: "echo out"
        case .fade: "crossfade"
        }
        return String(
            format: "Automix: %@, %@ BPM into %@ BPM, %@, %@, %@ into %@ %@, room %.1f s, voices fit %@", mixed, bpm(tail, nil),
            bpm(intro, foldedIn), how, shape, Tone.name(from), Tone.name(to), String(describing: heard), Double(room) / rate,
            voices.longest(rate: rate).map { String(format: "%.1f s", $0 / rate) } ?? "unknown"
        )
    }

    /// The first layout whose blend lands the incoming's first downbeat, or beat, on the outgoing's and ends on one
    /// within the room, both windows and the singing, nil past `maxGap` or where either has no beat
    static func synced(tail: Analysis, intro: Analysis, rate: Double, room: Int, voices: Voices, heard: Harmony) -> Synced? {
        guard rate > 0, rate.isFinite, let out = tail.beats, let next = intro.beats else { return nil }
        let (po, end) = (out.period, Double(tail.frames))
        // Guard against corrupt persisted periods outside plausible musical tempi before dividing or rounding to Int
        let sanePeriod = (60 * rate / 600)...(60 * rate / 15)
        guard sanePeriod.contains(po), sanePeriod.contains(next.period) else { return nil }
        let pi = fold(next.period, to: po)
        guard max(po / pi, pi / po) <= 1 + maxGap else { return nil }
        let span = spanSeconds * rate
        let outSpan = half(end, tailSeconds, rate)
        let inSpan = min(span, Double(intro.frames), half(Double(intro.frames), introSeconds, rate))
        let inBeatsPerClock = pi / next.period
        // When the incoming folds down to match a faster outgoing, whole incoming bars span multiple clock bars
        let barMultiple = inBeatsPerClock < 0.75 ? min(max(Int((1 / inBeatsPerClock).rounded()), 1), phrases[0]) : 1
        let canStretch = Stretch.Reader.rates.contains(rate)
        let candidates = layouts(
            gap: abs(60 * rate / po - 60 * rate / pi), most: voices.known && heard != .apart ? phrases[0] : unsungBars,
            detuned: heard == .detuned, outroBars: min(tail.outro, maxSeconds * rate) / (barBeats * po)
        )
        func fit(o0: Double, step: Double, d: Double, barred: Bool, trying list: [Layout]) -> Synced? {
            var failedAsIs = Set<Int>()
            func attempt(_ layout: Layout, asIsOnly: Bool = false) -> Synced? {
                let bars = layout.lead + layout.ramp + layout.settle
                if barred, barMultiple > 1, !bars.isMultiple(of: barMultiple) { return nil }
                let beats = barBeats * Double(bars)
                let asIs = abs(1 / po - 1 / pi) * (d + beats * po) <= maxDrift
                if (asIsOnly || !canStretch) && !asIs { return nil }
                if asIs && failedAsIs.contains(bars) { return nil }
                // The latest landing whose blend ends on the grid by the sound end
                let k = ((end - beats * po - o0) / step).rounded(.down)
                guard k >= 0 else {
                    if asIs { failedAsIs.insert(bars) }
                    return nil
                }
                let landing = o0 + k * step
                let last = landing + beats * po
                let start: Int
                let stretched: (clock: TempoClock, decks: Decks)?
                if asIs {
                    (start, stretched) = (Int((landing - d).rounded()), nil)
                } else {
                    start = Int((landing - d / pi * po).rounded())
                    let clock = TempoClock(
                        first: (Double(start) - landing) / po, outPeriod: po, inPeriod: pi, rampFrom: barBeats * Double(layout.lead),
                        rampTo: barBeats * Double(layout.lead + layout.ramp), end: beats
                    )
                    guard let decks = clock.decks else { return nil }
                    stretched = (clock, decks)
                }
                let (s, decks) = (Double(start), stretched?.decks)
                let frames = Int((stretched?.clock.frames ?? last - s).rounded())
                guard start >= 0, s >= end - Double(room), s >= end - span, last - s <= outSpan,
                      (decks?.incoming.songFrames(Double(frames)) ?? Double(frames)) <= inSpan,
                      voices.apart(
                          tail: end, frames: Double(frames), out: { decks?.outgoing.playedFrames($0 - s) ?? $0 - s },
                          into: { decks?.incoming.playedFrames($0) ?? $0 }, rate: rate
                      )
                else {
                    if asIs { failedAsIs.insert(bars) }
                    return nil
                }
                // A 1-bar blend trades mid-bar rather than at its final frame
                let traded = bars == 1
                    ? barBeats / 2
                    : barBeats * Double(tradedBar(for: layout, bars: bars, asIs: asIs, barred: barred, barMultiple: barMultiple))
                let at = stretched?.clock.frame(at: traded) ?? d + traded * po
                let landed: Landing = barred ? (phrases.contains(bars) && heard != .detuned ? .phrase : .bar) : .beat
                return Synced(
                    layout: layout, landing: landed, start: start, frames: frames, stretched: stretched,
                    trade: trade(ending: at, over: (stretched?.clock.period(at: at) ?? po) / 2, frames: Double(frames))
                )
            }
            for layout in list {
                if let found = attempt(layout) { return found }
            }
            // Slow tempi with tight voices still sync cleanly over one bar when tempi already agree
            if barMultiple == 1, barBeats * po >= 2.0 * rate, let found = attempt((0, 0, 1), asIsOnly: true) {
                return found
            }
            return nil
        }
        // Preserve strong-beat parity on beat alignment for both double-time and half-time folds
        let inBeat = next.downbeat.flatMap { pi > 1.5 * next.period ? $0.truncatingRemainder(dividingBy: pi) : nil } ?? next.first
        let (outBeat, outStep) = out.downbeat.flatMap { bar -> (Double, Double)? in
            guard barMultiple > 1 else { return nil }
            let stride = Double(barMultiple) * po
            return (bar.truncatingRemainder(dividingBy: stride), stride)
        } ?? (out.first, po)
        if let outBar = out.downbeat, let inBar = next.downbeat {
            if let found = fit(o0: outBar, step: barBeats * po, d: inBar, barred: true, trying: candidates) {
                return found
            }
            // Bar alignment can miss voices or room by a pickup or trailing bar, so retry short blends on the beat
            let short = candidates.filter { $0.lead + $0.ramp + $0.settle <= phrases[2] }
            return fit(o0: outBeat, step: outStep, d: inBeat, barred: false, trying: short)
        }
        return fit(o0: outBeat, step: outStep, d: inBeat, barred: false, trying: candidates)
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
            let sorted = all.sorted { rank($0) < rank($1) }
            // Zero-lead layouts come last so tight voices or half-time incoming bars still sync when longer ones cannot
            let brief = ramps.filter { $0 + 1 <= phrases[0] }.map { (lead: 0, ramp: $0, settle: 1) }.sorted { rank($0) < rank($1) }
            return sorted + brief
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
        if !within.isEmpty {
            // A 2-bar bar-synced blend when longer phrases don't fit room or voices
            return bpm <= steepSlope ? within + [(0, 1, 1)] : within
        }
        // Past `most` only to 8 bars, any longer unsynced
        let shortest = [phrases[2], phrases[1]].filter { $0 > most }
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
        let safeFrames = frames.isFinite ? max(frames, 0) : 0
        let safeLength = length.isFinite ? min(max(length, 0), safeFrames) : 0
        let safeEnd = end.isFinite ? end : safeFrames / 2
        return (Int(min(max(safeEnd - safeLength, 0), safeFrames - safeLength)), max(Int(safeLength), 1))
    }

    /// An item shorter than `seconds` is blended over half of it at most
    private static func half(_ frames: Double, _ seconds: Double, _ rate: Double) -> Double {
        frames < seconds * rate ? frames / 2 : .infinity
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
    /// From the smoothed loudness at each hop in dB, summed up small enough to keep
    fileprivate init(frames: Int, hop: Int, level: [Float], beats: Automix.Beats?, bass: Bool, voice: Automix.Voice?, tone: Automix.Tone?) {
        // The level's 90th percentile, the item at its loud, not a peak
        let loud = Self.percentile(level, at: level.count * 9 / 10)
        let quiet = level.prefix(Int(Automix.shortIntroSeconds) * Automix.hopsPerSecond).reduce(-Float.greatestFiniteMagnitude, max)
            - Automix.quietDB
        self.init(
            frames: frames, beats: beats, bass: bass, voice: voice, tone: tone,
            outro: Self.fadeOut(level, loud: loud, hop: hop),
            build: level.firstIndex { $0 >= quiet }.map { Double($0 * hop) } ?? Double(frames),
            endsLoud: level[max(level.count - Automix.hopsPerSecond, 0)...].contains { $0 >= loud - Automix.hardDB }
        )
    }

    /// 3-way quickselect, finding the percentile in linear time even on flat silent stretches
    private static func percentile(_ values: [Float], at target: Int) -> Float {
        guard !values.isEmpty else { return 0 }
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
        self.init(frames: frames, beats: beats, bass: bass, voice: voice, tone: tone, outro: outro, build: build, endsLoud: endsLoud)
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
        let bound = Double(Automix.Analysis.maxFrames)
        guard period > 0, period <= bound, first >= 0, first <= bound,
              downbeat.map({ $0.isFinite && $0 >= 0 && $0 <= bound }) ?? true
        else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Beats"))
        }
        self.init(period: period, first: first, downbeat: downbeat)
    }
}
