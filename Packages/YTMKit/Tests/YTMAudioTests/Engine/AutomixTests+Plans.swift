import Foundation
import Testing
@testable import YTMAudio

/// C, C 45 cents sharp so out of tune with it, and C sharp in tune but apart on the wheel
private let (inTune, detuned, apart) = (keyTone(0), keyTone(0, cents: 45), keyTone(1))

/// Loud noise as long as a synced plan's tail and intro
private let (loudTail, loudIntro) = (noise(34) { _ in 1 }, noise(30) { _ in 1 })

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
    (analysed(loudTail, seed: steadyBeats(out, bars: true), tone: tones.0), analysed(loudIntro, seed: steadyBeats(next, bars: true), tone: tones.1))
}

/// Accented kicks at `out` into `next` BPM over a synced plan's windows, keyed by `tones`
private func kicked(_ out: Double, _ next: Double, tones: (Automix.Tone?, Automix.Tone?) = (nil, nil)) -> (Automix.Analysis, Automix.Analysis) {
    (analysed(accented(out, 34, 1), tone: tones.0), analysed(accented(next, 30, 0), tone: tones.1))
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
    @Test func blendsOverAFadeOut() {
        // Found to the second
        let length = blendSeconds(noise(20, fadeOut))
        #expect((9.0...10.0).contains(length), "\(length) s")
    }

    @Test func blendsOverAQuietIntro() {
        let tail = analysed(noise(20) { _ in 1 })
        // Up to loud only in the intro's last half second, too
        for quiet in [7.0, 11.5] {
            let intro = analysed(noise(12) { $0 < quiet ? 0.1 : 1 })
            let mix = plan(tail, intro)
            #expect(abs(seconds(Double(mix.frames)) - quiet) < 0.4, "\(mix)")
        }
        // A 30 s intro loud only from 20 s, past any unsynced blend, is blended as its quiet 12 s alone
        let late = plan(tail, analysed(noise(30) { $0 < 20 ? 0.1 : 1 }))
        #expect(seconds(Double(late.frames)) == Automix.minSeconds, "\(late)")
    }

    @Test func blendsHardEndsBrieflyAndNeverPastHalfAShortTail() {
        #expect(blendSeconds(noise(20) { _ in 1 }) == Automix.minSeconds)
        let loud = analysed(noise(20) { _ in 1 })
        let short = analysed(noise(2) { _ in 1 })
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
        #expect(blendSeconds(faded) == Automix.maxSeconds)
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
        // Applause 12 dB under the music, to the end
        #expect(blendSeconds(noise(24) { $0 < 10 ? 1 : 0.25 }) == Automix.minSeconds)
    }

    @Test func blendsOnlyOverTheFadeOfMusicThatSwells() {
        // Faded 40 dB over the last 3 s
        let length = blendSeconds(
            noise(20) { t in
                let exponent = -2 * Float(max(t - 17, 0) / 3)
                return bars(t) * pow(10, exponent)
            }
        )
        #expect(length <= 6, "\(length) s")
    }

    @Test func leavesMusicThatSwellsAndStopsAlone() {
        // No 5 s hold
        #expect(blendSeconds(noise(20, bars)) == Automix.minSeconds)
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
            #expect(length == Automix.minSeconds, "rung out over \(ring) s")
        }
    }

    @Test func blendsOverAFadeLinearInAmplitude() {
        // Over 10 s, its first 4 s losing only 3 dB, which holds as the music
        let length = blendSeconds(noise(20) { 1 - max(Float($0) - 10, 0) / 10 })
        #expect((6.0...7.0).contains(length), "\(length) s")
    }

    @Test func blendsOverAtMostHalfAShortItem() {
        let mix = plan(analysed(noise(20, fadeOut)), analysed(noise(5) { _ in 1 }))
        #expect(seconds(Double(mix.frames)) == 2.5)
    }

    @Test func blendsOverAtMostHalfAShortOutgoingItem() {
        // Fading 40 dB over its last 4 s, which would otherwise be blended over whole
        let short = noise(5) { pow(10, -2 * Float(max($0 - 1, 0) / 4)) }
        let mix = plan(analysed(short), analysed(noise(12) { _ in 1 }))
        #expect(seconds(Double(mix.frames)) == 2.5, "\(mix)")
    }

    @Test func leavesAGapPastTheCapUnsynced() {
        // 26 percent apart, an item that stops is echoed out over its last four beats, one that fades swept across
        let intro = analysed(clicks(95.2, from: 0.37, for: 30))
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
        #expect(isSwept(faded, skew: false) && faded.decks == nil, "\(faded)")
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
        let tail = analysed(accented(124, 34, 1))
        let out = try #require(tail.beats)
        let bar = 4 * seconds(out.period)
        for phase in 0..<4 {
            let intro = analysed(accented(124, 30, phase))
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
        let tail = analysed(accented(120, 34, 1))
        let out = try #require(tail.beats)
        let first = try #require(out.downbeat)
        let (o0, bar) = (seconds(first), 4 * seconds(out.period))
        let span = Automix.spanSeconds * Fixtures.rate
        for bpm in [117.0, 124, 106] {
            let intro = analysed(accented(bpm, 30, 0))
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
        // Keys apart cap 130.1 into 137.9 at 4 bars, so the steeper ramp
        let (fast, faster) = kicked(130.1, 137.9, tones: (inTune, apart))
        #expect(synced(fast, faster, voices: voices(30, 30)).map { sizes($0.layout) } == [1, 2, 1])
        // 16 bars of 123.1 into 107.6 span past 30 s, so 8 with the steeper ramp
        let (slow, slower) = kicked(123.1, 107.6, tones: (inTune, keyTone(7)))
        let found = try #require(synced(slow, slower, voices: voices(30, 30)))
        #expect(found.stretched != nil && sizes(found.layout) == [1, 6, 1], "\(found)")
        // 123.1 into 107.7 with the singing unknown fits no 4 bars, so the 8 holding the steeper ramp, not an echo out
        let (unsung, unsungNext) = kicked(123.1, 107.7)
        #expect(synced(unsung, unsungNext).map { sizes($0.layout) } == [1, 6, 1])
        // 123.1 into 97.8 lies past the cap
        let (out, next) = kicked(123.1, 97.8)
        let (slowest, from) = (try #require(next.beats), try #require(out.beats))
        #expect(slowest.period / from.period > 1 + Automix.maxGap, "heard \(slowest) after \(from)")
        #expect(synced(out, next, voices: voices(30, 30)) == nil && plan(out, next).decks == nil)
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
            let tail = analysed(loudTail, seed: steadyBeats(120, bars: bars.0))
            let intro = analysed(loudIntro, seed: steadyBeats(121.2, bars: bars.1))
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
            let tail = analysed(noise(out) { _ in 1 }, seed: steadyBeats(120, bars: true))
            let intro = analysed(noise(next) { _ in 1 }, seed: steadyBeats(120, bars: true))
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
        // 6 s holds no 4 bars, 14 s holds 4 and 24 s 8
        let lengths = [6.0, 14, 24].map { limit in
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
        #expect(lengths == [0, 4, 8])
    }

    @Test func shortensForTheVoicesInTheStatedOrder() {
        // 150 into 168 BPM tries 16 bars then 8, and into 156 8 then 4, as the outgoing's last word comes later
        let tail = analysed(loudTail, seed: steadyBeats(150, bars: true))
        for (next, phrases) in [(168.0, Set([16, 8])), (156, [8, 4])] {
            let intro = analysed(loudIntro, seed: steadyBeats(next, bars: true))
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
        #expect(bars((inTune, apart), voices(30, 30)) == 4, "or where the keys are apart")
        #expect(bars((inTune, keyTone(7)), voices(30, 30)) == 8, "known and agreeing")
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
        let tail = analysed(noise(20, fadeOut))
        let intro = analysed(noise(12) { _ in 1 })
        #expect(plan(tail, intro, voices: voices(9, 1)).frames == plan(tail, intro).frames)
        let mix = plan(tail, intro, voices: voices(4, 1))
        #expect(seconds(Double(mix.frames)) == 4 + 1 + Automix.sungSlackSeconds)
        let blended = if case .blend = mix.style { true } else { false }
        #expect(blended, "\(mix)")
        // Too close to part, so swept with the overlap kept short
        let close = plan(tail, intro, voices: voices(0, 0.5))
        #expect(isSwept(close, skew: true), "\(close)")
        #expect(seconds(Double(close.frames)) == Automix.minSeconds)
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
        let mix = plan(analysed(loudTail, seed: beats, tone: inTune), analysed(noise(30) { $0 < 7 ? 0.1 : 1 }, seed: beats, tone: detuned))
        // 12 beats and the pickup
        let length = seconds(Double(mix.frames))
        #expect(length >= 12 * beat && length < 13 * beat, "\(mix)")
        #expect(offGrid(seconds(Double(mix.start)) + 0.13, 0.13, beat) < 0.001, "\(mix)")
    }

    @Test func singsOverDetunedKeysAsOverAny() {
        let beats = steadyBeats(124)
        let (faded, intro) = (noise(20, fadeOut), noise(12) { _ in 1 })
        let bare = plan(analysed(faded, seed: beats), analysed(intro, seed: beats), voices: voices(0, 0.5))
        let mix = plan(analysed(faded, seed: beats, tone: inTune), analysed(intro, seed: beats, tone: detuned), voices: voices(0, 0.5))
        #expect(isSwept(mix, skew: true) && mix.frames == bare.frames && mix.decks == nil, "\(mix)")
    }

    @Test func plansAsBeforeWhereKeysAgreeOrAreUnknown() {
        let (tail, intro) = (accented(124, 34, 1), accented(124, 30, 0))
        let bare = plan(analysed(tail), analysed(intro))
        let tones: [(Automix.Tone?, Automix.Tone?)] = [(inTune, keyTone(7)), (inTune, Fixtures.flatTone), (nil, apart)]
        for (out, next) in tones {
            let mix = plan(analysed(tail, tone: out), analysed(intro, tone: next))
            #expect(mix.frames == bare.frames && mix.start == bare.start, "\(mix)")
        }
    }

    @Test func keepsAFadeOutWhateverTheKeys() {
        let intro = noise(12) { _ in 1 }
        let faded = noise(20, fadeOut)
        #expect(plan(analysed(faded, tone: inTune), analysed(intro, tone: detuned)).frames == plan(analysed(faded), analysed(intro)).frames)
        // With bars, on the bar over a longer lead-in
        let (barred, bar) = (analysed(shaped(accented(124, 34, 1), lateFade), tone: inTune), 4 * 60 / 124.0)
        let onBar = plan(barred, analysed(accented(124, 30, 0), tone: detuned))
        let start = seconds(Double(onBar.start))
        #expect(seconds(Double(onBar.frames)) > 8 && offGrid(start + 0.13, 0.13 + 60 / 124.0, bar) < 0.012, "\(onBar)")
        // An end that stops into a quiet build, so the shortest where detuned, the build where only apart
        let (hard, build) = (noise(20) { _ in 1 }, noise(12) { $0 < 7 ? 0.1 : 1 })
        #expect(seconds(Double(plan(analysed(hard, tone: inTune), analysed(build, tone: detuned)).frames)) == Automix.minSeconds)
        #expect(plan(analysed(hard, tone: inTune), analysed(build, tone: apart)).frames == plan(analysed(hard), analysed(build)).frames)
        // Only the fade is kept, so a short one into a long build is the shortest too
        let short = noise(20) { pow(10, -2 * Float(max($0 - 18, 0) / 2)) }
        #expect(seconds(Double(plan(analysed(short, tone: inTune), analysed(build, tone: detuned)).frames)) == Automix.minSeconds)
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
}
