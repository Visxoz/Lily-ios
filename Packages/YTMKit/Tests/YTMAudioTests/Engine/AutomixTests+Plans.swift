import Foundation
import Testing
@testable import YTMAudio

/// C, C 45 cents sharp so out of tune with it, and C sharp in tune but apart on the wheel
private let (inTune, detuned, apart) = (keyTone(0), keyTone(0, cents: 45), keyTone(1))

/// Loud noise as long as a synced plan's tail; shorter steady-noise windows share exact prefixes of its meter
private let loudTail = noise(34) { _ in 1 }
private let loudTailMeter = metered(loudTail)

/// Pre-metered common noise curves reused across multiple plan tests
private let fadedNoiseMeter = metered(noise(20, fadeOut))
private let buildNoise7Meter = metered(noise(12) { $0 < 7 ? 0.1 : 1 })
private let bassNoiseMeter = metered(mixed([bass(60, 34, 0.8), noise(34) { _ in 0.2 }]))

/// Steady loud noise of `length` seconds (up to 34 s), sliced from `loudTailMeter` without re-filtering
private func loudNoise(
    _ length: Double, seed: Automix.Beats? = nil, voice: Automix.Voice? = nil, tone: Automix.Tone? = nil
) -> Automix.Analysis {
    loudTailMeter.analysis(frames: Int(length * Fixtures.rate), seed: seed, voice: voice, tone: tone)
}

private struct AccentedKey: Hashable, Sendable {
    let bpm: UInt64
    let length: UInt64
    let phase: Int
}

private let accentedMeterCache = Fixtures.CoalescedCache<AccentedKey, Metered>()

/// Pre-metered `accented(bpm, length, phase)` cached by parameters so tone variations skip re-filtering
private func accentedMeter(_ bpm: Double, _ length: Double, _ phase: Int) -> Metered {
    accentedMeterCache.value(for: AccentedKey(bpm: bpm.bitPattern, length: length.bitPattern, phase: phase)) {
        metered(accented(bpm, length, phase))
    }
}

/// Whether `mix` sweeps, its curves skewed as `skew` says
private func isSwept(_ mix: Automix.Mix, skew: Bool) -> Bool {
    if case .sweep(let skewed) = mix.style { skewed == skew } else { false }
}

/// A steady beat at `bpm` from 0.13 s, its first a downbeat where `bars`
private func steadyBeats(_ bpm: Double, bars: Bool = false) -> Automix.Beats {
    let first = 0.13 * Fixtures.rate
    return Automix.Beats(period: 60 / bpm * Fixtures.rate, first: first, downbeat: bars ? first : nil)
}

/// A loud tail into a loud intro on steady beats in bars at `out` and `next` BPM, keyed by `tones`
private func seeded(_ out: Double, _ next: Double, tones: (Automix.Tone?, Automix.Tone?) = (nil, nil)) -> (Automix.Analysis, Automix.Analysis) {
    (loudNoise(34, seed: steadyBeats(out, bars: true), tone: tones.0), loudNoise(30, seed: steadyBeats(next, bars: true), tone: tones.1))
}

/// Accented kicks at `out` into `next` BPM over a synced plan's windows, keyed by `tones`
private func kicked(_ out: Double, _ next: Double, tones: (Automix.Tone?, Automix.Tone?) = (nil, nil)) -> (Automix.Analysis, Automix.Analysis) {
    (accentedMeter(out, 34, 1).analysis(tone: tones.0), accentedMeter(next, 30, 0).analysis(tone: tones.1))
}

/// 40 dB down over the last 10 s of 34
private func lateFade(_ t: Double) -> Float {
    let exponent = -2 * Float(max(t - 24, 0) / 10)
    return pow(10, exponent)
}

/// The bars a synced blend runs
private func barsRun(_ found: Automix.Synced) -> Int {
    sizes(found.layout).reduce(0, +)
}

extension AutomixTests {
    @Test func favoursRealPhraseEdgesAndKeepsTheOldOrderOnATie() throws {
        var (tail, intro) = seeded(120, 120)
        let clear = voices(34, 30)
        let original = try #require(synced(tail, intro, voices: clear))
        #expect(barsRun(original) == 8)
        let flat = try #require(MusicCues(seconds: 30, vocals: [], bass: [], drums: [], phrases: []))
        intro.cues = flat
        #expect(synced(tail, intro, voices: clear)?.start == original.start)

        // The last eight seconds finish a phrase on both songs.
        let entry = seconds(Double(original.start)) + 8.13
        tail.cues = MusicCues(seconds: 34, vocals: [], bass: [], drums: [], phrases: [entry])
        intro.cues = MusicCues(seconds: 30, vocals: [], bass: [], drums: [], phrases: [8.13])
        let shorter = try #require(synced(tail, intro, voices: clear))
        #expect(barsRun(shorter) == 4)
        #expect(shorter.start >= original.start)
        #expect(shorter.start + shorter.frames <= tail.frames)
    }

    @Test func keepsAnAnswerInAGapButRefusesVoicesOnTopOfEachOther() throws {
        let rate = Fixtures.rate
        let beat = steadyBeats(120, bars: true)
        func window(_ spans: [Range<Double>]) throws -> Automix.Analysis {
            let cues = try #require(MusicCues(seconds: 30, vocals: spans, bass: [], drums: [], phrases: []))
            var window = loudNoise(30, seed: beat, voice: cues.voice(rate: rate, frames: Int(30 * rate)))
            window.cues = cues
            return window
        }
        let intro = try window([4..<5, 9..<11])
        let answer = try window([16..<17, 19..<20])
        let together = try window([16..<20])
        func cost(_ tail: Automix.Analysis, _ sung: Sung = Sung()) -> Double? {
            let voice = Automix.Voices(sung, tail: tail, intro: intro, tailEnd: 100, introStart: 0, rate: rate)
            return voice.cost(tail: 30 * rate, start: 14 * rate, frames: 16 * rate, decks: nil, rate: rate)
        }
        #expect(answer.voice == together.voice)
        #expect(cost(answer) != nil)
        #expect(cost(answer, Sung(current: [86..<87, 89..<90], next: [4..<5, 9..<11])) != nil)
        #expect(cost(together) == nil)
        #expect(cost(answer, Sung(current: [84..<92], next: [4..<5])) == nil)
        #expect(cost(together, Sung(current: [81..<82], next: [9..<10])) == nil)
        let late = try window([29..<30])
        let instrumental = try window([])
        let end = Automix.Voices(Sung(), tail: late, intro: instrumental, tailEnd: 100, introStart: 0, rate: rate)
        #expect(end.cost(tail: 30 * rate, start: 14 * rate, frames: 15 * rate, decks: nil, rate: rate) == nil)
        #expect(end.cost(tail: 30 * rate, start: 14 * rate, frames: 16 * rate, decks: nil, rate: rate) != nil)
    }

    @Test func hearsTheClashOnlyAfterStretching() throws {
        let out = try #require(Stretch([(0, 1), (10, 1.2)]))
        let into = try #require(Stretch([(0, 0.8), (10, 1)]))
        let singing = Automix.Singing(out: [24.9..<25.1], into: [4.1..<4.4], intro: 30)
        #expect(!singing.clash(start: 20, frames: 10, decks: nil))
        #expect(singing.clash(start: 20, frames: 10, decks: Automix.Decks(outgoing: out, incoming: into)))
        #expect(!singing.clash(start: 20, frames: 3, decks: Automix.Decks(outgoing: out, incoming: into)))
    }

    @Test func blendsOverAFadeOut() {
        // Found to the second
        let length = seconds(Double(plan(fadedNoiseMeter.analysis(), loudNoise(12)).frames))
        #expect((9.0...10.0).contains(length), "\(length) s")
    }

    @Test func blendsOverAQuietIntro() {
        let tail = loudNoise(20)
        // Up to loud only in the intro's last half second, too, and never under the aim of two that hold
        for (quiet, intro) in [(7.0, buildNoise7Meter.analysis()), (11.5, analysed(noise(12) { $0 < 11.5 ? 0.1 : 1 }))] {
            let mix = plan(tail, intro)
            #expect(abs(seconds(Double(mix.frames)) - max(quiet, Automix.blendSeconds)) < 0.4, "\(mix)")
        }
        // A 30 s intro loud only from 20 s, past any unsynced blend, is blended as its quiet 12 s alone
        let late = plan(tail, analysed(noise(30) { $0 < 20 ? 0.1 : 1 }))
        #expect(seconds(Double(late.frames)) == Automix.blendSeconds, "\(late)")
    }

    @Test func blendsHardEndsOverTheAimAndNeverPastHalfAShortTail() {
        let loud = loudNoise(20)
        #expect(seconds(Double(plan(loud, loudNoise(12)).frames)) == Automix.blendSeconds)
        let short = loudNoise(2)
        #expect(plan(short, loud).frames == 48_000)
    }

    @Test func landsTheIncomingBeatOnTheOutgoing() throws {
        // Equal tempi play as they are, so the clicks must line up whatever the phase
        let tail = analysed(clicks(124, from: 0.21, for: 34))
        let out = try #require(tail.beats)
        for step in 0..<10 {
            let offset = 0.01 + 0.048 * Double(step)
            let mix = plan(tail, analysed(clicks(124, from: offset, for: 30)))
            // Against where the clicks really are, not where they were heard
            let off = offGrid(seconds(Double(mix.start)) + offset, 0.21, 60 / 124.0)
            #expect(off < 0.003, "\(step): \(off) s off the beat")
            #expect(mix.decks == nil && (16...17).contains(Double(mix.frames) / out.period), "\(step): 4 bars and the pickup, \(mix)")
            // Traded over half a beat, ending on an outgoing beat
            guard case .blend(let trade?) = mix.style else {
                Issue.record("\(step): \(mix)")
                continue
            }
            #expect(abs(seconds(Double(trade.length)) - 30 / 124.0) < 0.001, "\(step): \(mix)")
            let end = seconds(Double(mix.start + trade.at + trade.length))
            #expect(offGrid(end, seconds(out.first), seconds(out.period)) < 0.001, "\(step): \(mix)")
        }
    }

    @Test func blendsOverASlowFadeOfMusic() {
        // 40 dB over 30 s, which the music's own swell slows to under 1 dB in some seconds
        let music = mixed([kicks(124, 24) { _ in 0.6 }, saw(41.2, 24, 0.25), noise(24) { _ in 0.2 }])
        let faded = shaped(music) { pow(10, Float(-2 * $0 / 30)) }
        // The longest, less what lands the incoming on one of its bars
        let length = blendSeconds(faded)
        #expect(length > Automix.maxSeconds - 4 * 60 / 124.0 && length <= Automix.maxSeconds, "\(length) s")
    }

    @Test func blendsOverAFadeIntoHiss() {
        // 60 dB over 10 s, then tape hiss 44 dB down
        let length = blendSeconds(
            noise(22) { t in
                let exponent = -3 * Float(max(t - 10, 0) / 10)
                return pow(10, exponent) + 0.006
            }
        )
        #expect((11.0...12.0).contains(length), "\(length) s")
    }

    @Test func leavesASofterSectionHeldToTheEndAlone() {
        // Applause 12 dB under the music, to the end, so blended as any end that holds
        #expect(blendSeconds(noise(24) { $0 < 10 ? 1 : 0.25 }) == Automix.blendSeconds)
    }

    @Test func blendsOnlyOverTheFadeOfMusicThatSwells() {
        // Faded 40 dB over the last 3 s
        let length = seconds(
            analysed(
                noise(20) { t in
                    let exponent = -2 * Float(max(t - 17, 0) / 3)
                    return bars(t) * pow(10, exponent)
                }
            ).outro
        )
        #expect(length <= 6, "\(length) s")
    }

    @Test func leavesMusicThatSwellsAndStopsAlone() {
        // No 5 s hold
        #expect(blendSeconds(noise(20, bars)) == Automix.blendSeconds)
    }

    @Test func blendsOverAFadeOutOfAQuieterSection() {
        let length = blendSeconds(
            noise(24) { t in
                if t < 4 { return 1 }
                if t < 14 { return 0.4 }
                let exponent = -0.25 * Float(t - 14)
                return 0.4 * pow(10, exponent)
            }
        )
        #expect((9.0...10.0).contains(length), "\(length) s")
    }

    @Test func leavesASoftEndingThatStopsAlone() {
        // A last verse 8 dB down whose final chord rings out, 80 dB over `ring`
        for ring in [0.0, 1.0, 3.0] {
            let length = blendSeconds(
                noise(18 + ring) { t in
                    if t < 6 { return 1 }
                    if t < 18 { return 0.4 }
                    let exponent = Float(-4 * (t - 18) / ring)
                    return 0.4 * pow(10, exponent)
                }
            )
            #expect(length == Automix.blendSeconds, "rung out over \(ring) s")
        }
    }

    @Test func blendsOverAFadeLinearInAmplitude() {
        // Over 10 s, its first 4 s losing only 3 dB, which holds as the music
        let length = seconds(analysed(noise(20) { 1 - max(Float($0) - 10, 0) / 10 }).outro)
        #expect((6.0...7.0).contains(length), "\(length) s")
    }

    @Test func blendsOverAtMostHalfAShortItem() {
        let mix = plan(fadedNoiseMeter.analysis(), loudNoise(5))
        #expect(seconds(Double(mix.frames)) == 2.5)
    }

    @Test func blendsOverAtMostHalfAShortOutgoingItem() {
        // Fading 40 dB over its last 4 s, which would otherwise be blended over whole
        let short = noise(5) { pow(10, -2 * Float(max($0 - 1, 0) / 4)) }
        let mix = plan(analysed(short), loudNoise(12))
        #expect(seconds(Double(mix.frames)) == 2.5, "\(mix)")
    }

    @Test func handsAGapPastTheCapOverOnTheBeat() {
        // 31 percent apart, an item that stops is echoed out over its last four beats, one that fades takes the
        // incoming's first click on one of its own
        let intro = analysed(clicks(91.6, from: 0.37, for: 30))
        let hard = clicks(120, from: 0.21, for: 34)
        let tail = analysed(hard)
        let mix = plan(tail, intro)
        guard case .echo(let beat) = mix.style else {
            Issue.record("\(mix)")
            return
        }
        #expect(abs(beat - 24_000) < 50, "\(mix)")
        #expect(mix.decks == nil && mix.start == tail.frames - mix.frames)
        #expect((3.0...4.0).contains(Double(mix.frames) / Double(beat)))
        let faded = plan(analysed(shaped(hard, lateFade)), intro)
        guard case .drop(let at, let rise) = faded.style else {
            Issue.record("\(faded)")
            return
        }
        // Neither stretched, nothing of the outgoing skipped, and both clicks where they really are
        #expect(faded.decks == nil && faded.start + faded.frames == tail.frames && rise == at, "\(faded)")
        #expect(offGrid(seconds(Double(faded.start + at)), 0.21, 0.5) < 0.003, "\(faded)")
        #expect(offGrid(seconds(Double(at)), 0.37, 60 / 91.6) < 0.003, "\(faded)")
        // Washed from where the fade is 9 dB down, 2.25 s into its 10
        #expect((7.0...10.0).contains(seconds(Double(faded.frames - at))), "\(faded)")
    }

    @Test func foldsDoubleTimeOntoTheBeat() {
        #expect(Automix.fold(250, to: 500) == 500)
        #expect(Automix.fold(1_000, to: 500) == 500)
        #expect(Automix.fold(600, to: 500) == 600)
        #expect(Automix.fold(720, to: 500) == 360)
        #expect(Automix.fold(700, to: 500) == 700)
    }

    @Test func landsTheFirstDownbeatOnADownbeat() throws {
        let beat = 60 / 124.0
        let tail = accentedMeter(124, 34, 1).analysis()
        let out = try #require(tail.beats)
        let bar = 4 * seconds(out.period)
        for phase in 0..<4 {
            let intro = accentedMeter(124, 30, phase).analysis()
            let next = try #require(intro.beats)
            let mix = plan(tail, intro)
            // Against where the downbeats really are
            let off = offGrid(seconds(Double(mix.start)) + 0.13 + Double(phase) * beat, 0.13 + beat, 4 * beat)
            #expect(off < 0.012, "\(phase): \(off) s off, \(mix)")
            // Traded on an incoming bar line
            guard case .blend(let trade?) = mix.style, let downbeat = next.downbeat else {
                Issue.record("\(phase): \(mix)")
                continue
            }
            #expect(offGrid(seconds(Double(trade.at + trade.length) - downbeat), 0, bar) < 0.001, "\(phase): \(mix)")
        }
    }

    @Test func blendsAPhraseWhereBothHaveBars() throws {
        // Neither fades nor builds, so a phrase of 4 bars with the singing unknown
        let (tail, intro) = kicked(124, 124)
        let unknown = try #require(synced(tail, intro))
        #expect(unknown.landing == .phrase && barsRun(unknown) == 4, "\(unknown)")
        // Unless the singing comes closer than any phrase
        let close = plan(tail, intro, voices: voices(1, 2))
        #expect(close.decks == nil && seconds(Double(close.frames)) <= 2 + 1 + Automix.sungSlackSeconds, "\(close)")
        // 1 percent apart, so a phrase on the clock
        let (out, next) = kicked(120, 121.2)
        let near = try #require(synced(out, next))
        #expect(near.stretched != nil && near.landing == .phrase && barsRun(near) == 4, "\(near)")
    }

    @Test func playsTempiThatAgreeAsTheyAre() throws {
        let (tail, intro) = kicked(124, 124)
        let found = try #require(synced(tail, intro, voices: voices(30, 30)))
        #expect(found.stretched == nil && found.landing == .phrase && sizes(found.layout) == [4, 2, 2], "\(found)")
        let mix = plan(tail, intro, voices: voices(30, 30))
        #expect(mix.decks == nil && mix.start == found.start && mix.frames == found.frames, "\(mix)")
    }

    @Test func blendsEightBarsOfTwoLoudSongs() throws {
        let (tail, intro) = kicked(120, 121.2)
        let found = try #require(synced(tail, intro, voices: voices(30, 30)))
        #expect(found.stretched != nil && found.landing == .phrase && sizes(found.layout) == [4, 2, 2], "\(found)")
        // 32 beats between the two tempi, after the incoming's pickup of 0.13 s
        let mix = plan(tail, intro, voices: voices(30, 30))
        let beats: ClosedRange<Double> = 32 * 60 / 121.2...32 * 60 / 120 + 0.2
        #expect(beats.contains(seconds(Double(mix.frames))), "\(mix)")
    }

    @Test func prefersTheClockToAShortBlendAsIs() throws {
        // Together as they are over 4 bars but not 8
        let (tail, intro) = seeded(120, 120.55)
        let short = try #require(synced(tail, intro))
        #expect(short.stretched == nil && barsRun(short) == 4, "\(short)")
        let long = try #require(synced(tail, intro, voices: voices(30, 30)))
        #expect(long.stretched != nil && long.landing == .phrase && sizes(long.layout) == [4, 2, 2], "\(long)")
    }

    @Test func meetsAFarTempoOnOneClock() throws {
        let tail = accentedMeter(120, 34, 1).analysis()
        let out = try #require(tail.beats)
        let first = try #require(out.downbeat)
        let (o0, bar) = (seconds(first), 4 * seconds(out.period))
        let span = Automix.spanSeconds * Fixtures.rate
        for bpm in [117.0, 124, 106] {
            let intro = accentedMeter(bpm, 30, 0).analysis()
            let downbeat = try #require(intro.beats?.downbeat, "\(bpm)")
            let found = try #require(synced(tail, intro, voices: voices(30, 30)), "\(bpm)")
            let decks = try #require(found.stretched, "\(bpm)").decks
            let heard = { (frame: Double) in Double(found.start) + decks.outgoing.songFrames(frame) }
            // The incoming's first downbeat on an outgoing one through both curves
            #expect(offGrid(seconds(heard(decks.incoming.playedFrames(downbeat))), o0, bar) < 0.001, "\(bpm)")
            // Ending on one by the sound end, each deck within the model's window
            let last = heard(Double(found.frames))
            #expect(offGrid(seconds(last), o0, bar) < 0.001 && last <= Double(tail.frames), "\(bpm)")
            #expect(last - Double(found.start) <= span && decks.incoming.songFrames(Double(found.frames)) <= span, "\(bpm)")
        }
    }

    @Test func laysOutPairsAsTheyWereHeard() throws {
        // Keys apart cap 130.1 into 137.9 at 8 bars, as both carry bass to trade
        let (fast, faster) = kicked(130.1, 137.9, tones: (inTune, apart))
        #expect(synced(fast, faster, voices: voices(30, 30)).map { sizes($0.layout) } == [2, 4, 2])
        // 16 bars of 123.1 into 107.6 span past 30 s, so 8 with the steeper ramp
        let (slow, slower) = kicked(123.1, 107.6, tones: (inTune, keyTone(7)))
        let found = try #require(synced(slow, slower, voices: voices(30, 30)))
        #expect(found.stretched != nil && sizes(found.layout) == [1, 6, 1], "\(found)")
        // 123.1 into 107.7 with the singing unknown fits no 4 bars under 5 BPM a bar, so the 8 that do, not an echo out
        let (unsung, unsungNext) = kicked(123.1, 107.7)
        #expect(synced(unsung, unsungNext).map { sizes($0.layout) } == [1, 6, 1])
        // 123.1 into 93.9 lies past the cap
        let (out, next) = kicked(123.1, 93.9)
        let (slowest, from) = (try #require(next.beats), try #require(out.beats))
        #expect(slowest.period / from.period > 1 + Automix.maxGap, "heard \(slowest) after \(from)")
        #expect(synced(out, next, voices: voices(30, 30)) == nil && plan(out, next).decks == nil)
    }

    @Test func syncsBetweenCloseVoicesAtAnyTempoGap() {
        let layout = { (next: Double, voices: Automix.Voices) in
            let (tail, intro) = seeded(120, next)
            return synced(tail, intro, voices: voices).map { sizes($0.layout) }
        }
        // The voices leave 4 bars, so straight in 18 or 26 BPM apart, and 2 bars 9 apart
        #expect(layout(138, voices(6, 4)) == [0, 3, 1])
        #expect(layout(146, voices(6, 4)) == [0, 3, 1])
        #expect(layout(129, voices(2.5, 1)) == [0, 1, 1])
        #expect(layout(131, voices(2.5, 1)) == nil, "no 2 bars past 10 BPM")
        // Still the longest phrase that fits where the voices allow it
        #expect(layout(138, voices(30, 30)) == [1, 6, 1])
        #expect(layout(129, voices(30, 30)) == [2, 4, 2])
    }

    @Test func meetsDoubleTimeAnOctaveDown() throws {
        // 140 BPM heard as 70 under 75, so sped up by 75 / 70 with its first downbeat on an outgoing one
        let (tail, intro) = seeded(75, 140)
        let out = try #require(tail.beats)
        let downbeat = try #require(intro.beats?.downbeat)
        let found = try #require(synced(tail, intro, voices: voices(30, 30)))
        let decks = try #require(found.stretched).decks
        #expect(abs(decks.incoming.songFrames(1_000) / 1_000 - 75 / 70.0) < 1e-3, "\(found)")
        let landed = Double(found.start) + decks.outgoing.songFrames(decks.incoming.playedFrames(downbeat))
        #expect(offGrid(seconds(landed), seconds(out.downbeat ?? .nan), 4 * seconds(out.period)) < 0.001, "\(found)")
    }

    @Test func landsOnTheBeatWhereOnlyOneHasBars() throws {
        for bars in [(true, false), (false, true)] {
            let tail = loudNoise(34, seed: steadyBeats(120, bars: bars.0))
            let intro = loudNoise(30, seed: steadyBeats(121.2, bars: bars.1))
            let out = try #require(tail.beats)
            let next = try #require(intro.beats)
            let found = try #require(synced(tail, intro, voices: voices(30, 30)), "\(bars)")
            let decks = try #require(found.stretched, "\(bars)").decks
            // The incoming's first beat on an outgoing one, wherever their bars fall
            let landed = Double(found.start) + decks.outgoing.songFrames(decks.incoming.playedFrames(next.first))
            #expect(found.landing == .beat && offGrid(seconds(landed), seconds(out.first), seconds(out.period)) < 0.001, "\(bars): \(found)")
        }
    }

    @Test func blendsAtMostHalfAShortWindowOnTheBeat() throws {
        // A 20 s tail or intro holds 4 bars at 120 BPM in its half, not 8
        for (out, next) in [(20.0, 30.0), (34, 20)] {
            let tail = loudNoise(out, seed: steadyBeats(120, bars: true))
            let intro = loudNoise(next, seed: steadyBeats(120, bars: true))
            let found = try #require(synced(tail, intro, voices: voices(30, 30)), "\(out) into \(next)")
            #expect(barsRun(found) == 4 && found.frames <= min(tail.frames, intro.frames) / 2, "\(out) into \(next): \(found)")
        }
    }

    @Test func blendsDetunedKeysOverTheSteeperRamp() throws {
        // 7.8 BPM apart, so 1+2+1 bars before the gentler 1+4+1
        let (tail, intro) = seeded(120, 127.8, tones: (inTune, detuned))
        let found = try #require(synced(tail, intro, voices: voices(30, 30)))
        #expect(found.stretched != nil && sizes(found.layout) == [1, 2, 1] && found.landing == .bar, "\(found)")
    }

    @Test func keepsTheBlendWithinTheRoomAndWindows() {
        let (tail, intro) = kicked(120, 124)
        let span = Automix.spanSeconds * Fixtures.rate
        // 3 s holds no synced blend, 6 s holds 2 bars, 14 s holds 4 and 24 s 8
        let lengths = [3.0, 6.0, 14, 24].map { limit in
            let room = Int(limit * Fixtures.rate)
            let mix = Automix.plan(tail: tail, intro: intro, rate: Fixtures.rate, room: room, voices: voices(30, 30))
            #expect(mix.start >= tail.frames - room, "\(limit) s: \(mix)")
            guard let decks = mix.decks else {
                #expect(mix.frames <= room, "\(limit) s: \(mix)")
                return 0
            }
            let (out, into) = (decks.outgoing.songFrames(Double(mix.frames)), decks.incoming.songFrames(Double(mix.frames)))
            #expect(out <= span && into <= span && Double(mix.start) + out <= Double(tail.frames), "\(limit) s: \(mix)")
            // Bars of about 2 s
            return Int((Double(mix.frames) / (2 * Fixtures.rate)).rounded())
        }
        #expect(lengths == [0, 2, 4, 8])
    }

    @Test func shortensForTheVoicesInTheStatedOrder() {
        // 150 into 168 BPM tries 16 bars then 8 then 4, and into 156 8 then 4 then 2, as the outgoing's last word comes later
        let tail = loudNoise(34, seed: steadyBeats(150, bars: true))
        for (next, phrases) in [(168.0, Set([16, 8, 4])), (156, [8, 4, 2])] {
            let intro = loudNoise(30, seed: steadyBeats(next, bars: true))
            let order = Automix.layouts(gap: next - 150, most: 16, detuned: false, outroBars: 0).map(sizes)
            let taken = stride(from: 26.0, through: 0, by: -1).compactMap { last in
                synced(tail, intro, voices: voices(last, 2)).flatMap { order.firstIndex(of: sizes($0.layout)) }
            }
            #expect(taken == taken.sorted(), "\(next): \(taken)")
            #expect(Set(taken.map { order[$0].reduce(0, +) }) == phrases, "\(next): \(taken)")
        }
    }

    @Test func capsAtFourBarsWhereSingingIsUnknown() {
        let bars = { (tones: (Automix.Tone?, Automix.Tone?), voices: Automix.Voices) in
            let (tail, intro) = seeded(120, 121.2, tones: tones)
            return synced(tail, intro, voices: voices).map(barsRun)
        }
        #expect(bars((nil, nil), Automix.Voices()) == 4)
        #expect(bars((inTune, apart), voices(30, 30)) == 4, "or where the keys are apart with no bass to trade")
        #expect(bars((inTune, keyTone(7)), voices(30, 30)) == 8, "known and agreeing")
    }

    @Test func runsEightBarsOfKeysApartWhereBothCarryBass() {
        let bars = { (tones: (Automix.Tone?, Automix.Tone?), voices: Automix.Voices) in
            let tail = bassNoiseMeter.analysis(seed: steadyBeats(120, bars: true), tone: tones.0)
            let intro = bassNoiseMeter.analysis(frames: Int(30 * Fixtures.rate), seed: steadyBeats(121.2, bars: true), tone: tones.1)
            return synced(tail, intro, voices: voices).map(barsRun)
        }
        #expect(bars((inTune, apart), voices(30, 30)) == 8)
        #expect(bars((inTune, apart), Automix.Voices()) == 4, "the singing unknown")
        #expect(bars((inTune, detuned), voices(30, 30)) == 3, "detuned as short as ever")
    }

    @Test func blendsDetunedKeysOverTheShortestLayout() throws {
        let (tail, intro) = seeded(120, 121.2, tones: (inTune, detuned))
        let found = try #require(synced(tail, intro, voices: voices(30, 30)))
        #expect(sizes(found.layout) == [1, 1, 1] && found.landing == .bar, "\(found)")
        // A fade-out kept by a longer lead-in
        let faded = analysed(shaped(loudTail, lateFade), seed: steadyBeats(120, bars: true), tone: inTune)
        let over = try #require(synced(faded, intro, voices: voices(30, 30)))
        #expect(over.layout.lead > 1 && over.layout.ramp == 1 && over.layout.settle == 1, "\(over)")
        // A fade of 20 s kept over its last 12 alone, 6 bars at 120 BPM
        let long = analysed(shaped(loudTail) { pow(10, -2 * Float(max($0 - 14, 0) / 20)) }, seed: steadyBeats(120, bars: true), tone: inTune)
        let bounded = try #require(synced(long, intro, voices: voices(30, 30)))
        #expect(sizes(bounded.layout) == [4, 1, 1], "\(bounded)")
    }

    @Test func tradesTheBassOnTheRampsMiddleDownbeat() throws {
        let (tail, intro) = kicked(120, 124)
        let found = try #require(synced(tail, intro, voices: voices(30, 30)))
        let (clock, decks) = try #require(found.stretched)
        // E4 R2 X2, so the downbeat 5 bars in
        #expect(sizes(found.layout) == [4, 2, 2])
        let end = clock.frame(at: 20)
        #expect(abs(Double(found.trade.at + found.trade.length) - end) <= 2, "\(found.trade) for \(end)")
        // Half the incoming's beat as its deck plays it
        let played = decks.incoming.songFrames(Double(found.trade.at + found.trade.length)) - decks.incoming.songFrames(Double(found.trade.at))
        #expect(abs(seconds(played) - 30 / 124.0) < 0.002, "\(found.trade)")
        guard case .blend(let trade?) = plan(tail, intro, voices: voices(30, 30)).style else {
            Issue.record("no trade")
            return
        }
        #expect(trade == found.trade)
    }

    @Test func shortensABlendSoTheIncomingSingsAfterTheOutgoing() {
        let tail = fadedNoiseMeter.analysis()
        let intro = loudNoise(12)
        #expect(plan(tail, intro, voices: voices(9, 1)).frames == plan(tail, intro).frames)
        let mix = plan(tail, intro, voices: voices(4, 1))
        #expect(seconds(Double(mix.frames)) == 4 + 1 + Automix.sungSlackSeconds)
        let blended = if case .blend = mix.style { true } else { false }
        #expect(blended, "\(mix)")
        // Too close to part, so swept with the overlap kept short
        let close = plan(tail, intro, voices: voices(0, 0.5))
        #expect(isSwept(close, skew: true), "\(close)")
        #expect(seconds(Double(close.frames)) == 0.5 + Automix.sungSlackSeconds)
    }

    @Test func blendsDetunedKeysBrieflyOnTheBar() {
        let (beat, bar) = (60 / 124.0, 4 * 60 / 124.0)
        let (tail, intro) = kicked(124, 124, tones: (inTune, detuned))
        let mix = plan(tail, intro)
        // 3 bars and the pickup
        let length = seconds(Double(mix.frames))
        #expect(length >= 3 * bar && length < 3 * bar + beat, "\(mix)")
        #expect(offGrid(seconds(Double(mix.start)) + 0.13, 0.13 + beat, bar) < 0.012, "\(mix)")
    }

    @Test func blendsDetunedKeysBrieflyOnTheBeat() {
        let beat = 60 / 124.0
        let beats = steadyBeats(124)
        let mix = plan(loudNoise(34, seed: beats, tone: inTune), analysed(noise(30) { $0 < 7 ? 0.1 : 1 }, seed: beats, tone: detuned))
        // 12 beats and the pickup
        let length = seconds(Double(mix.frames))
        #expect(length >= 12 * beat && length < 13 * beat, "\(mix)")
        #expect(offGrid(seconds(Double(mix.start)) + 0.13, 0.13, beat) < 0.001, "\(mix)")
    }

    @Test func singsOverDetunedKeysAsOverAny() {
        let beats = steadyBeats(124)
        let bare = plan(fadedNoiseMeter.analysis(seed: beats), loudNoise(12, seed: beats), voices: voices(0, 0.5))
        let mix = plan(fadedNoiseMeter.analysis(seed: beats, tone: inTune), loudNoise(12, seed: beats, tone: detuned), voices: voices(0, 0.5))
        #expect(isSwept(mix, skew: true) && mix.frames == bare.frames && mix.decks == nil, "\(mix)")
    }

    @Test func plansAsBeforeWhereKeysAgreeOrAreUnknown() {
        let (tail, intro) = (accentedMeter(124, 34, 1), accentedMeter(124, 30, 0))
        let bare = plan(tail.analysis(), intro.analysis())
        let tones: [(Automix.Tone?, Automix.Tone?)] = [(inTune, keyTone(7)), (inTune, Fixtures.flatTone), (nil, apart)]
        for (out, next) in tones {
            let mix = plan(tail.analysis(tone: out), intro.analysis(tone: next))
            #expect(mix.frames == bare.frames && mix.start == bare.start, "\(mix)")
        }
    }

    @Test func keepsAFadeOutWhateverTheKeys() {
        #expect(plan(fadedNoiseMeter.analysis(tone: inTune), loudNoise(12, tone: detuned)).frames == plan(fadedNoiseMeter.analysis(), loudNoise(12)).frames)
        // With bars, on the bar over a longer lead-in
        let (barred, bar) = (analysed(shaped(accented(124, 34, 1), lateFade), tone: inTune), 4 * 60 / 124.0)
        let onBar = plan(barred, accentedMeter(124, 30, 0).analysis(tone: detuned))
        let start = seconds(Double(onBar.start))
        #expect(seconds(Double(onBar.frames)) > 8 && offGrid(start + 0.13, 0.13 + 60 / 124.0, bar) < 0.012, "\(onBar)")
        // An end that stops into a quiet build, so the shortest where detuned, the build where only apart
        #expect(seconds(Double(plan(loudNoise(20, tone: inTune), buildNoise7Meter.analysis(tone: detuned)).frames)) == Automix.minSeconds)
        #expect(plan(loudNoise(20, tone: inTune), buildNoise7Meter.analysis(tone: apart)).frames == plan(loudNoise(20), buildNoise7Meter.analysis()).frames)
        // Only the fade is kept, so a short one into a long build is the shortest too
        let short = noise(20) { pow(10, -2 * Float(max($0 - 18, 0) / 2)) }
        #expect(seconds(Double(plan(analysed(short, tone: inTune), buildNoise7Meter.analysis(tone: detuned)).frames)) == Automix.minSeconds)
    }

    @Test func meetsTheBeatTheWayTheKeysAgree() {
        // Keys decide how long, the tempi whether on the clock or as they are
        for (out, next) in [(120.0, 121.2), (120, 120)] {
            let lengths = [keyTone(0, cents: -25), keyTone(7), apart, detuned].compactMap { tone -> Int? in
                let (tail, intro) = seeded(out, next, tones: (inTune, tone))
                guard let found = synced(tail, intro, voices: voices(30, 30)) else { return nil }
                #expect((found.stretched != nil) == (out != next), "\(out) into \(next): \(found)")
                return barsRun(found)
            }
            #expect(lengths == [8, 8, 4, 3], "\(out) into \(next)")
        }
    }

    @Test func shortensABlendOnTheBeat() throws {
        let tail = analysed(clicks(124, from: 0.21, for: 34))
        let intro = analysed(clicks(124, from: 0.05, for: 30))
        let long = try #require(synced(tail, intro, voices: voices(30, 30)))
        let short = try #require(synced(tail, intro, voices: voices(6, 1)))
        #expect(barsRun(long) == 8 && barsRun(short) == 4, "\(long), \(short)")
        #expect(short.landing == .beat && offGrid(seconds(Double(short.start)) + 0.05, 0.21, 60 / 124.0) < 0.003, "\(short)")
    }

    @Test func mixesHalfAndDoubleTimeWithinTightVoices() throws {
        // Exact half-to-double-time regression, 89 BPM into 180 BPM with 7.3 s vocal clearance
        let introFrames = Int(30 * Fixtures.rate)
        let inPeriod = 60 / 180.0 * Fixtures.rate
        let first = 0.13 * Fixtures.rate
        let intros = (0..<4).map { phase in
            bassNoiseMeter.analysis(
                frames: introFrames,
                seed: Automix.Beats(period: inPeriod, first: first, downbeat: first + Double(phase) * inPeriod)
            )
        }
        let room = Int(53.9 * Fixtures.rate)
        let tight = voices(2.8, 3.0)
        for length in [30.0, 30.7, 31.4, 32.1] {
            let tail = bassNoiseMeter.analysis(frames: Int(length * Fixtures.rate), seed: steadyBeats(89, bars: true))
            let out = try #require(tail.beats)
            for (phase, intro) in intros.enumerated() {
                let next = try #require(intro.beats)
                let heard = Automix.harmony(out: tail.tone?.key, next: intro.tone?.key)
                let found = try #require(
                    Automix.synced(tail: tail, intro: intro, rate: Fixtures.rate, room: room, voices: tight, heard: heard),
                    "\(length) s, phase \(phase)"
                )
                let mix = Automix.plan(tail: tail, intro: intro, rate: Fixtures.rate, room: room, voices: tight)
                guard case .blend(let trade?) = mix.style else {
                    Issue.record("\(length) s, phase \(phase): \(mix)")
                    continue
                }
                #expect(trade.length > 0 && abs(Automix.fold(next.period, to: out.period) - 60 * Fixtures.rate / 90) < 1e-6, "\(mix)")
                let inAnchor = found.landing == .beat ? next.first : (next.downbeat ?? next.first)
                let outAnchor = found.landing == .beat ? out.first : (out.downbeat ?? out.first)
                let gridStep = found.landing == .beat ? out.period : 4 * out.period
                let played = mix.decks?.incoming.playedFrames(inAnchor) ?? inAnchor
                let landed = Double(mix.start) + (mix.decks?.outgoing.songFrames(played) ?? played)
                #expect(offGrid(seconds(landed), seconds(outAnchor), seconds(gridStep)) < 0.002, "\(length) s, phase \(phase): \(mix)")
                // Evaluate outside `#expect` with explicit closure types so type-checking stays instantaneous
                let start = Double(mix.start)
                let decks = mix.decks
                let voicesApart: Bool = tight.apart(
                    tail: Double(tail.frames),
                    frames: Double(mix.frames),
                    out: { (frame: Double) -> Double in
                        let offset = frame - start
                        return decks?.outgoing.playedFrames(offset) ?? offset
                    },
                    into: { (frame: Double) -> Double in
                        decks?.incoming.playedFrames(frame) ?? frame
                    },
                    rate: Fixtures.rate
                )
                #expect(voicesApart, "\(length) s, phase \(phase): \(mix)")
            }
        }
    }

    @Test func alignsHalfTimeIncomingBarsAndBassTrade() throws {
        // 180 BPM into 89 and 90 BPM folds the incoming to double speed, so bars and bass trade snap to whole incoming bars
        let introFrames = Int(30 * Fixtures.rate)
        let tail = bassNoiseMeter.analysis(seed: steadyBeats(180, bars: true))
        for (inBPM, budget) in [(89.0, voices(30, 30)), (89.0, voices(4, 2)), (89.0, voices(1.5, 1.5)), (90.0, voices(30, 30))] {
            let intro = bassNoiseMeter.analysis(frames: introFrames, seed: steadyBeats(inBPM, bars: true))
            let next = try #require(intro.beats)
            let inDownbeat = try #require(next.downbeat)
            let inBar = 4 * seconds(next.period)
            let found = try #require(synced(tail, intro, voices: budget), "\(inBPM), \(budget)")
            #expect(found.landing != .beat && barsRun(found).isMultiple(of: 2), "\(inBPM): \(found)")
            let decks = found.stretched?.decks
            let endSong = decks?.incoming.songFrames(Double(found.frames)) ?? Double(found.frames)
            let bars = barsRun(found)
            // Stretched and exact-octave blends land within 2 ms, short as-is blends stay within maxDrift
            let limit = decks != nil || inBPM == 90 ? 0.002 : 0.1 * 60 / 180.0 + 0.002
            #expect(offGrid(seconds(endSong - inDownbeat), 0, inBar) < limit, "\(inBPM): end off incoming bar, \(found)")
            let tradeEnd = Double(found.trade.at + found.trade.length)
            let tradedSong = decks?.incoming.songFrames(tradeEnd) ?? tradeEnd
            if bars > 2 {
                #expect(offGrid(seconds(tradedSong - inDownbeat), 0, inBar) < limit, "\(inBPM): trade off incoming bar, \(found)")
            } else {
                #expect(tradeEnd < Double(found.frames), "\(inBPM): 1-bar half-time trades mid-blend, \(found)")
            }
            if inBPM == 89 {
                let mix = plan(tail, intro, voices: budget)
                guard case .blend = mix.style else {
                    Issue.record("expected synced blend for 89 BPM: \(mix)")
                    continue
                }
                let out = try #require(tail.beats)
                #expect(abs(Automix.fold(next.period, to: out.period) - 60 * Fixtures.rate / 178) < 1e-6, "\(mix)")
            }
        }
    }

    @Test func ignoresOutgoingSingingPastTheBlendsCutEnd() throws {
        // Outgoing's last word falls past the blend's cut end, so it is never heard and must not reject the blend
        let cut = Automix.Voices(last: 0.2 * Fixtures.rate, first: 5.8 * Fixtures.rate, timed: false)
        #expect(cut.apart(tail: 10 * Fixtures.rate, frames: 5.5 * Fixtures.rate, out: { $0 - 2 * Fixtures.rate }, into: { $0 }, rate: Fixtures.rate))
        #expect(!cut.apart(tail: 10 * Fixtures.rate, out: { $0 - 2 * Fixtures.rate }, into: { $0 }, rate: Fixtures.rate))
        let tail = loudNoise(32.3, seed: steadyBeats(89, bars: true))
        let intro = loudNoise(30, seed: steadyBeats(90, bars: true))
        let found = try #require(synced(tail, intro, voices: cut))
        #expect(found.landing == .bar && barsRun(found) == 2, "\(found)")
    }

    @Test func fallsBackToBeatAlignmentWhenBarsMissVoices() throws {
        // A late incoming downbeat and trailing bar gap push bar alignment past the voices, so synced lands on the beat
        let tail = loudNoise(33.8, seed: steadyBeats(120, bars: true))
        let inPeriod = 60 / 124.0 * Fixtures.rate
        let first = 0.13 * Fixtures.rate
        let intro = loudNoise(30, seed: Automix.Beats(period: inPeriod, first: first, downbeat: first + 3 * inPeriod))
        let tight = Automix.Voices(last: 0.5 * Fixtures.rate, first: 4.5 * Fixtures.rate, timed: false)
        let found = try #require(synced(tail, intro, voices: tight))
        #expect(found.landing == .beat && found.stretched != nil && barsRun(found) == 2, "\(found)")
        let (out, next) = (try #require(tail.beats), try #require(intro.beats))
        let decks = try #require(found.stretched).decks
        let landed = Double(found.start) + decks.outgoing.songFrames(decks.incoming.playedFrames(next.first))
        #expect(offGrid(seconds(landed), seconds(out.first), seconds(out.period)) < 0.002, "\(found)")
    }

    @Test func echoRequiresAtLeastTwoBeats() {
        // Fewer than two beats leaves no room for a repeat after the dry first beat
        let short = loudNoise(1.5, seed: steadyBeats(75))
        let intro = loudNoise(30, seed: steadyBeats(120))
        let mix = plan(short, intro)
        let echoed = if case .echo = mix.style { true } else { false }
        #expect(!echoed, "\(mix)")
        // A full hard-ending tail with beats past the tempo cap still echoes out
        let full = analysed(clicks(120, from: 0.21, for: 20))
        let normal = plan(full, analysed(clicks(95.2, from: 0.37, for: 20)))
        let echoedFull = if case .echo = normal.style { true } else { false }
        #expect(echoedFull, "\(normal)")
    }

    @Test func scalesAnalysisAcrossSampleRates() throws {
        let (srcRate, dstRate) = (44_100.0, 48_000.0)
        let ratio = dstRate / srcRate
        func measureMeter(_ length: Double, gain: (Double) -> Float) -> Metered {
            let frames = Int(length * srcRate)
            let draw = Fixtures.white(1)
            let left = Fixtures.wave(frames) { draw() * gain(Double($0) / srcRate) }
            let mono = Fixtures.wave(frames) { 0.5 * (left[$0] + draw() * gain(Double($0) / srcRate)) }
            var meter = Automix.Meter(rate: srcRate, frames: frames)
            Fixtures.feed(mono, piece: frames) { meter.add(mono: $0, count: $1) }
            return Metered(meter: meter)
        }
        let steady20 = measureMeter(20) { _ in 1 }
        let steady4 = measureMeter(4) { _ in 1 }
        let seed = Automix.Beats(period: 60 / 120 * srcRate, first: 0.13 * srcRate, downbeat: 0.63 * srcRate)
        let src = steady20.analysis(seed: seed, voice: .sung(first: 1.5 * srcRate, last: 14 * srcRate), tone: inTune)
        let dst = src.scaled(by: ratio)
        #expect(dst.frames == Int((Double(src.frames) * ratio).rounded()))
        #expect(dst.bass == src.bass && dst.tone == src.tone)
        let (bSrc, bDst) = (try #require(src.beats), try #require(dst.beats))
        #expect(abs(bDst.period - bSrc.period * ratio) < 1e-6)
        #expect(abs(bDst.first - bSrc.first * ratio) < 1e-6)
        #expect(abs((try #require(bDst.downbeat)) - (try #require(bSrc.downbeat)) * ratio) < 1e-6)
        guard case .sung(let first, let last) = dst.voice else {
            Issue.record("expected sung voice, got \(String(describing: dst.voice))")
            return
        }
        #expect(abs(first - 1.5 * dstRate) < 1e-6 && abs(last - 14 * dstRate) < 1e-6)
        #expect(steady4.analysis(voice: .unsung).scaled(by: ratio).voice == .unsung)
        #expect(steady4.analysis(voice: nil).scaled(by: ratio).voice == nil)
        // Outro and build durations stay unchanged in seconds once scaled to the destination rate
        let loud = measureMeter(12) { _ in 1 }.analysis()
        let faded = measureMeter(20, gain: fadeOut).analysis()
        let fade44 = Automix.plan(tail: faded, intro: loud, rate: srcRate, room: .max, voices: Automix.Voices())
        let fade48 = Automix.plan(tail: faded.scaled(by: ratio), intro: loud.scaled(by: ratio), rate: dstRate, room: .max, voices: Automix.Voices())
        #expect(Double(fade48.frames) / dstRate > 8 && abs(Double(fade48.frames) / dstRate - Double(fade44.frames) / srcRate) < 0.01)
        let hard = steady20.analysis()
        let build = measureMeter(12) { $0 < 7 ? 0.1 : 1 }.analysis()
        let build44 = Automix.plan(tail: hard, intro: build, rate: srcRate, room: .max, voices: Automix.Voices())
        let build48 = Automix.plan(tail: hard.scaled(by: ratio), intro: build.scaled(by: ratio), rate: dstRate, room: .max, voices: Automix.Voices())
        #expect(Double(build48.frames) / dstRate > 6 && abs(Double(build48.frames) / dstRate - Double(build44.frames) / srcRate) < 0.01)
        // Hard ending stays eligible for echo out at the scaled beat period
        let distant = Automix.plan(tail: dst, intro: loudNoise(30, seed: steadyBeats(91.6)), rate: dstRate, room: .max, voices: Automix.Voices())
        guard case .echo(let beat) = distant.style else {
            Issue.record("expected echo out, got \(distant)")
            return
        }
        #expect(abs(beat - 24_000) < 50, "\(distant)")
    }

    @Test func tradesMidBarOnOneBarAsIsBlend() throws {
        // 1-bar slow as-is fallback must trade bass around mid-bar, not in the final half-beat
        let tail = loudNoise(34, seed: steadyBeats(89, bars: true))
        let intro = loudNoise(30, seed: steadyBeats(89, bars: true))
        let found = try #require(synced(tail, intro, voices: voices(2.0, 2.0)))
        #expect(barsRun(found) == 1 && found.stretched == nil, "\(found)")
        let ratio = Double(found.trade.at + found.trade.length) / Double(found.frames)
        #expect(ratio > 0.35 && ratio < 0.70, "expected mid-bar trade, ended at \(ratio)")
    }

    @Test func doesNotApplyTimedSlackPastTheBlendsCutEnd() {
        // Timed slack only forgives a lyric ending inside the blend, never active singing continuing past it
        let active = Automix.Voices(last: 0, first: 1.5 * Fixtures.rate, timed: true)
        #expect(!active.apart(tail: 10 * Fixtures.rate, frames: 3 * Fixtures.rate, out: { $0 }, into: { $0 }, rate: Fixtures.rate))
        let finishing = Automix.Voices(last: 7.2 * Fixtures.rate, first: 1.5 * Fixtures.rate, timed: true)
        #expect(finishing.apart(tail: 10 * Fixtures.rate, frames: 3 * Fixtures.rate, out: { $0 }, into: { $0 }, rate: Fixtures.rate))
    }

    @Test func preservesStrongBeatParityWhenDoubleTimeFallsBackToBeatAlignment() throws {
        // Incoming downbeat sits on an odd beat index, so double-time beat fallback must still land on strong beats
        let tail = loudNoise(33.8, seed: steadyBeats(85, bars: true))
        let inPeriod = 60 / 176.0 * Fixtures.rate
        let first = 0.05 * Fixtures.rate
        let intro = loudNoise(30, seed: Automix.Beats(period: inPeriod, first: first, downbeat: first + 3 * inPeriod))
        let found = try #require(synced(tail, intro, voices: voices(2.0, 4.5)))
        #expect(found.landing == .beat, "\(found)")
        let (out, next) = (try #require(tail.beats), try #require(intro.beats))
        let decks = try #require(found.stretched).decks
        let inBar = try #require(next.downbeat)
        let landed = Double(found.start) + decks.outgoing.songFrames(decks.incoming.playedFrames(inBar))
        #expect(offGrid(seconds(landed), seconds(out.first), seconds(out.period)) < 0.002, "downbeat landed off-beat: \(found)")
    }

    @Test func echoesOverTwoToThreeBeatsWhenSungWindowIsShort() {
        // 70 BPM has 0.857 s beats: 4 beats is 3.43 s, so a 2.5 s untimed voice window still fits a 2-beat echo
        let tail = loudNoise(34, seed: steadyBeats(70))
        let intro = loudNoise(30, seed: steadyBeats(110))
        let untimed = Automix.Voices(last: 1.2 * Fixtures.rate, first: 1.3 * Fixtures.rate, timed: false)
        let mix = plan(tail, intro, voices: untimed)
        guard case .echo(let beat) = mix.style else {
            Issue.record("expected shorter echo out, got \(mix)")
            return
        }
        #expect(mix.frames >= 2 * beat && Double(mix.frames) <= 2.5 * Fixtures.rate + 1, "\(mix)")
    }

    @Test func skipsAnEchoThatWouldCutOffTheLastWordEvenWhileTheIntroIsUnknown() throws {
        var tail = loudNoise(34, seed: steadyBeats(120), voice: .sung(first: 32.5 * Fixtures.rate, last: 34 * Fixtures.rate))
        let intro = loudNoise(30, seed: steadyBeats(155))
        tail.cues = MusicCues(seconds: 34, vocals: [32.5..<34], bass: [], drums: [], phrases: [])
        let voice = Automix.Voices(Sung(), tail: tail, intro: intro, tailEnd: 120, introStart: 0, rate: Fixtures.rate)
        #expect(voice.quietTail == 0 && !voice.known)
        let mix = plan(tail, intro, voices: voice)
        #expect(isSwept(mix, skew: false))
        #expect(voice.cost(tail: 34 * Fixtures.rate, start: 30 * Fixtures.rate, frames: 3 * Fixtures.rate, decks: nil, rate: Fixtures.rate) == nil)
    }

    @Test func protectsLyricsBeforeEitherScanReturns() {
        let (tail, intro) = seeded(120, 155)
        let voice = Automix.Voices(Sung(current: [118..<120]), tail: tail, intro: intro, tailEnd: 120, introStart: 0, rate: Fixtures.rate)
        #expect(voice.quietTail == 0 && !voice.known)
        #expect(isSwept(plan(tail, intro, voices: voice), skew: false))
        #expect(voice.cost(tail: 34 * Fixtures.rate, start: 30 * Fixtures.rate, frames: 3 * Fixtures.rate, decks: nil, rate: Fixtures.rate) == nil)
    }

    @Test func keepsMeasuredVocalsWhileWaitingForTheIntro() {
        let rate = Fixtures.rate
        var tail = loudNoise(30, voice: .sung(first: 28 * rate, last: 29.5 * rate))
        tail.cues = MusicCues(seconds: 30, vocals: [28..<29.5], bass: [], drums: [], phrases: [])
        let words = Sung(current: [8..<12], next: [0..<10])
        let voice = Automix.Voices(words, tail: tail, intro: loudNoise(30), tailEnd: 30, introStart: 0, rate: rate)
        #expect(voice.longest(rate: rate) == rate / 2)
        #expect(voice.cost(tail: 30 * rate, start: 22 * rate, frames: 8 * rate, decks: nil, rate: rate) == nil)
        let intro = loudNoise(30)
        #expect(plan(tail, intro, voices: voice).frames == Int(3 * rate / MusicCues.ticks))
    }

    @Test func relaxesOnlyTheHeldPartOfAnAudibleLine() {
        let rate = Fixtures.rate
        var tail = loudNoise(30, voice: .sung(first: 24 * rate, last: 27.5 * rate))
        tail.cues = MusicCues(seconds: 30, vocals: [24..<27.5], bass: [], drums: [], phrases: [])
        var intro = loudNoise(30, voice: .sung(first: 6 * rate, last: 9 * rate))
        intro.cues = MusicCues(seconds: 30, vocals: [6..<9], bass: [], drums: [], phrases: [])
        func heard(_ line: Range<Double>) -> Automix.Voices {
            Automix.Voices(Sung(current: [line]), tail: tail, intro: intro, tailEnd: 100, introStart: 0, rate: rate)
        }
        #expect(heard(94..<99).longest(rate: rate) == 8.5 * rate)
        #expect(heard(97.5..<100).quietTail == 0, "the next line starts just as the detected singing stops")
    }

    @Test func ranksBeatOnlyBlendsByWhereTheFirstWordLands() throws {
        let rate = Fixtures.rate
        let beat = steadyBeats(120)
        var tail = loudNoise(34, seed: beat, voice: .unsung)
        var intro = loudNoise(30, seed: beat, voice: .sung(first: 4 * rate, last: 8 * rate))
        tail.cues = MusicCues(seconds: 34, vocals: [], bass: [], drums: [], phrases: [])
        intro.cues = MusicCues(seconds: 30, vocals: [4..<8], bass: [], drums: [], phrases: [])
        let voice = Automix.Voices(Sung(), tail: tail, intro: intro, tailEnd: 34, introStart: 0, rate: rate)
        let chosen = try #require(synced(tail, intro, voices: voice))
        #expect(chosen.landing == .beat && barsRun(chosen) == 4)
    }

    @Test func leavesTheBassAloneIfTheNextBassArrivesTooLate() {
        for beat in [steadyBeats(120, bars: true), nil] {
            var tail = bassNoiseMeter.analysis(seed: beat)
            var intro = bassNoiseMeter.analysis(frames: Int(30 * Fixtures.rate), seed: beat)
            if beat == nil {
                tail.beats = nil
                intro.beats = nil
            }
            tail.cues = MusicCues(seconds: 34, vocals: [], bass: [0..<34], drums: [], phrases: [])
            intro.cues = MusicCues(seconds: 30, vocals: [], bass: [14..<30], drums: [], phrases: [])
            let mix = plan(tail, intro, voices: voices(34, 30))
            guard case .blend(let swap) = mix.style else {
                Issue.record("expected a plain blend")
                continue
            }
            #expect(tail.bass && intro.bass && swap == nil)
        }
    }

    @Test(arguments: [1.2, 1.3, 1.4])
    func keepsBothSingersApartInAShortSweep(clearance: Double) throws {
        let rate = Fixtures.rate
        var tail = loudNoise(30), intro = loudNoise(30)
        tail.beats = nil
        intro.beats = nil
        tail.cues = MusicCues(seconds: 30, vocals: [25..<(30 - clearance)], bass: [], drums: [], phrases: [])
        intro.cues = MusicCues(seconds: 30, vocals: [clearance..<4], bass: [], drums: [], phrases: [])
        tail.voice = tail.cues?.voice(rate: rate, frames: tail.frames)
        intro.voice = intro.cues?.voice(rate: rate, frames: intro.frames)
        let voices = Automix.Voices(Sung(), tail: tail, intro: intro, tailEnd: 30, introStart: 0, rate: rate)
        let mix = plan(tail, intro, voices: voices)
        let singing = try #require(voices.singing)
        #expect(mix.frames > 0 && mix.start + mix.frames == tail.frames)
        #expect(!singing.clash(start: Double(mix.start), frames: Double(mix.frames), decks: mix.decks))
    }

    @Test func shortensTheOverlapWhenBothSongsAreSungToTheEdge() {
        let rate = Fixtures.rate
        var (tail, intro) = seeded(120, 155)
        tail.cues = MusicCues(seconds: 34, vocals: [30..<34], bass: [], drums: [], phrases: [])
        intro.cues = MusicCues(seconds: 30, vocals: [0..<3], bass: [], drums: [], phrases: [])
        tail.voice = tail.cues?.voice(rate: rate, frames: tail.frames)
        intro.voice = intro.cues?.voice(rate: rate, frames: intro.frames)
        let voice = Automix.Voices(Sung(), tail: tail, intro: intro, tailEnd: 34, introStart: 0, rate: rate)
        let mix = plan(tail, intro, voices: voice)
        #expect(mix.start + mix.frames == tail.frames)
        #expect(mix.frames == Int(PlaybackEngine.fadeInSeconds * rate))
        if case .fade(.equalPower) = mix.style {} else { Issue.record("expected a short crossfade") }
    }

    @Test func syncsDetunedHalfTimePairsOnWholeIncomingBars() throws {
        // 180 -> 89 BPM detuned has barMultiple 2, so even zero-lead layout (0, 1, 1) syncs onto whole incoming bars
        let (tail, intro) = seeded(180, 89, tones: (inTune, detuned))
        let found = try #require(synced(tail, intro, voices: voices(30, 30)))
        #expect(found.landing == .bar && barsRun(found) == 2, "\(found)")
    }

    @Test func skipsStretchedDecksOutsideStretchRateRange() {
        // Rates under 16 kHz cannot instantiate `Stretch.Reader`, so `synced` must not plan stretched decks there
        let rate = 12_000.0
        let bed = metered(stereo(30, rate: rate) { _ in 0.5 }, rate: rate)
        func make(_ bpm: Double) -> Automix.Analysis {
            let period = 60 / bpm * rate
            return bed.analysis(seed: Automix.Beats(period: period, first: 0.1 * rate, downbeat: 0.1 * rate), voice: .unsung)
        }
        #expect(Automix.synced(tail: make(120), intro: make(126), rate: rate, room: .max, voices: Automix.Voices(), heard: .unknown) == nil)
    }

    @Test func preservesStrongBeatParityWhenHalfTimeFallsBackToBeatAlignment() throws {
        // Fast 180 BPM into 89 BPM without incoming downbeats must land slow incoming beats on strong outgoing beats
        let outPeriod = 60 / 180.0 * Fixtures.rate
        let tail = loudNoise(
            30.35,
            seed: Automix.Beats(period: outPeriod, first: 0, downbeat: 0)
        )
        let intro = loudNoise(30, seed: Automix.Beats(period: 60 / 89.0 * Fixtures.rate, first: 0.1 * Fixtures.rate, downbeat: nil))
        let found = try #require(synced(tail, intro, voices: voices(2.5, 2.5)))
        #expect(found.landing == .beat, "\(found)")
        let (out, next) = (try #require(tail.beats), try #require(intro.beats))
        let outDownbeat = try #require(out.downbeat)
        let decks = found.stretched?.decks
        let played = decks?.incoming.playedFrames(next.first) ?? next.first
        let landed = Double(found.start) + (decks?.outgoing.songFrames(played) ?? played)
        // Must land on an even outgoing beat, beats 1 or 3, never an odd off-beat
        #expect(offGrid(seconds(landed), seconds(outDownbeat), 2 * seconds(out.period)) < 0.002, "landed off strong beat: \(found)")
    }

    @Test func rejectsCorruptPersistedAnalysesWithoutTrapping() {
        let bad = [
            #"{"frames":-5,"bass":false,"outro":0,"build":0,"endsLoud":true}"#,
            #"{"frames":999999999999,"bass":false,"outro":0,"build":0,"endsLoud":true}"#,
            #"{"frames":48000,"bass":false,"outro":-1,"build":0,"endsLoud":true}"#,
            #"{"frames":48000,"beats":{"period":1e30,"first":0},"bass":false,"outro":0,"build":0,"endsLoud":true}"#,
            #"{"frames":48000,"beats":{"period":24000,"first":-100},"bass":false,"outro":0,"build":0,"endsLoud":true}"#,
        ]
        for json in bad {
            #expect((try? JSONDecoder().decode(Automix.Analysis.self, from: Data(json.utf8))) == nil, "\(json)")
        }
        let badTail = #"{"end":-10,"analysis":{"frames":48000,"bass":false,"outro":0,"build":0,"endsLoud":true}}"#
        #expect((try? JSONDecoder().decode(AutomixAnalyses.Tail.self, from: Data(badTail.utf8))) == nil)
    }
}
