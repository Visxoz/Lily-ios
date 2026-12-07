import Foundation
import Testing
@testable import YTMAudio

extension AutomixTests {
    @Test func blendsOverAFadeOut() {
        // Found to the second.
        let length = blendSeconds(noise(20, fadeOut))
        #expect((9.0...10.0).contains(length), "\(length) s")
    }

    @Test func blendsOverAQuietIntro() {
        let tail = analysed(noise(20) { _ in 1 })
        // Up to loud only in the intro's last half second, too.
        for quiet in [7.0, 11.5] {
            let intro = analysed(noise(12) { $0 < quiet ? 0.1 : 1 })
            let mix = plan(tail, intro)
            #expect(abs(seconds(Double(mix.frames)) - quiet) < 0.4, "\(mix)")
        }
    }

    @Test func blendsHardEndsBrieflyAndNeverPastTheTail() {
        #expect(blendSeconds(noise(20) { _ in 1 }) == Automix.minSeconds)
        let loud = analysed(noise(20) { _ in 1 })
        let short = analysed(noise(2) { _ in 1 })
        #expect(plan(short, loud).frames == 96_000)
    }

    @Test func landsTheIncomingBeatOnTheOutgoing() throws {
        // A hard end plans the shortest blend and a 16 s fade the longest, so alignment must stay within both
        // bounds whatever the phases.
        let tails = [clicks(124, from: 0.21, for: 20), fadedClicks(124)].map { analysed($0) }
        for step in 0..<40 {
            let offset = 0.01 + 0.012 * Double(step)
            let intro = analysed(clicks(124, from: offset, for: 12))
            let next = try #require(intro.beats)
            for (which, tail) in tails.enumerated() {
                let mix = plan(tail, intro)
                // Against where the clicks really are, not where they were heard.
                let start = seconds(Double(tail.frames) - Double(mix.frames))
                let off = offGrid(start + offset, 0.21, 60 / 124.0)
                #expect(off < 0.003, "\(which)/\(step): \(off) s off the beat")
                let length = seconds(Double(mix.frames))
                #expect((Automix.minSeconds...Automix.maxSeconds).contains(length), "\(which)/\(step): \(length) s")
                // Traded over half a beat, ending on an incoming beat.
                guard case .blend(let trade?) = mix.style else {
                    Issue.record("\(which)/\(step): \(mix)")
                    continue
                }
                #expect(trade.length == Int(next.period / 2), "\(which)/\(step): \(mix)")
                let end = Double(trade.at + trade.length) - next.first
                let beats = end / next.period
                #expect(abs(beats - beats.rounded()) < 0.01, "\(which)/\(step): the trade ends \(end) frames from the first beat")
            }
        }
    }

    @Test func blendsOverASlowFadeOfMusic() {
        // 40 dB over 30 s, which the music's own swell slows to under 1 dB in some seconds.
        let music = mixed([kicks(124, 24) { _ in 0.6 }, saw(41.2, 24, 0.25), noise(24) { _ in 0.2 }])
        let faded = shaped(music) { pow(10, Float(-2 * $0 / 30)) }
        #expect(blendSeconds(faded) == Automix.maxSeconds)
    }

    @Test func blendsOverAFadeIntoHiss() {
        // 60 dB over 10 s, then tape hiss 44 dB down.
        let length = blendSeconds(
            noise(22) { t in
                let exponent = -3 * Float(max(t - 10, 0) / 10)
                return pow(10, exponent) + 0.006
            }
        )
        #expect((11.0...12.0).contains(length), "\(length) s")
    }

    @Test func leavesASofterSectionHeldToTheEndAlone() {
        // Applause 12 dB under the music, to the end.
        #expect(blendSeconds(noise(24) { $0 < 10 ? 1 : 0.25 }) == Automix.minSeconds)
    }

    @Test func blendsOnlyOverTheFadeOfMusicThatSwells() {
        // Faded 40 dB over the last 3 s.
        let length = blendSeconds(
            noise(20) { t in
                let exponent = -2 * Float(max(t - 17, 0) / 3)
                return bars(t) * pow(10, exponent)
            }
        )
        #expect(length <= 6, "\(length) s")
    }

    @Test func leavesMusicThatSwellsAndStopsAlone() {
        // No 5 s hold.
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
        // A last verse 8 dB down whose final chord rings out, 80 dB over `ring`.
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
        // Over 10 s, its first 4 s losing only 3 dB, which holds as the music.
        let length = blendSeconds(noise(20) { 1 - max(Float($0) - 10, 0) / 10 })
        #expect((6.0...7.0).contains(length), "\(length) s")
    }

    @Test func blendsOverAtMostHalfAShortItem() {
        let mix = plan(analysed(noise(20, fadeOut)), analysed(noise(5) { _ in 1 }))
        #expect(seconds(Double(mix.frames)) == 2.5)
    }

    @Test func leavesBeatsThatWouldDriftApart() {
        // 6.7% apart, past what varispeed takes: an item that stops is echoed out over its last four beats, one that
        // fades swept across.
        let intro = analysed(clicks(128, from: 0.37, for: 12))
        let hard = clicks(120, from: 0.21, for: 20)
        let mix = plan(analysed(hard), intro)
        guard case .echo(let beat) = mix.style else {
            Issue.record("\(mix)")
            return
        }
        #expect(abs(beat - 24_000) < 50, "\(mix)")
        #expect(mix.warp == nil)
        #expect((3.0...4.0).contains(Double(mix.frames) / Double(beat)))
        let faded = plan(analysed(shaped(hard, fadeOut)), intro)
        let swept = if case .sweep(skew: false) = faded.style { true } else { false }
        #expect(swept, "\(faded)")
        #expect(faded.warp == nil)
    }

    @Test func foldsDoubleTimeOntoTheBeat() {
        #expect(Automix.fold(250, to: 500) == 500)
        #expect(Automix.fold(1_000, to: 500) == 500)
        #expect(Automix.fold(600, to: 500) == 600)
    }

    @Test func landsTheFirstDownbeatOnADownbeat() throws {
        let (beat, bar) = (60 / 124.0, 4 * 60 / 124.0)
        let hard = accented(124, 20, 1)
        for (which, tail) in [hard, shaped(hard, longFade)].map({ analysed($0) }).enumerated() {
            for phase in 0..<4 {
                let intro = analysed(accented(124, 12, phase))
                let next = try #require(intro.beats)
                let mix = plan(tail, intro)
                let start = seconds(Double(tail.frames) - Double(mix.frames))
                // Against where the downbeats really are.
                let off = offGrid(start + 0.13 + Double(phase) * beat, 0.13 + beat, bar)
                #expect(off < 0.012, "\(which)/\(phase): \(off) s off, \(mix)")
                // Traded on an incoming bar line.
                guard case .blend(let trade?) = mix.style, let downbeat = next.downbeat else {
                    Issue.record("\(which)/\(phase): \(mix)")
                    continue
                }
                let end = seconds(Double(trade.at + trade.length) - downbeat)
                #expect(offGrid(end, 0, bar) < 0.001, "\(which)/\(phase): \(mix)")
            }
        }
    }

    @Test func blendsAPhraseWhereBothHaveBars() {
        // Neither fades nor builds, so a phrase of 4 bars, unless the singing comes closer
        let bar = 4 * 60 / 124.0
        let (tail, intro) = (analysed(accented(124, 20, 1)), analysed(accented(124, 12, 0)))
        let mix = plan(tail, intro)
        let length = seconds(Double(mix.frames))
        #expect(abs(length - 4 * bar) <= bar / 2 && mix.warp == nil, "\(mix)")
        let close = seconds(Double(plan(tail, intro, voices: voices(1, 2)).frames))
        #expect(close <= 2 + 1 + Automix.sungSlackSeconds, "\(close) s")
        // 1% apart, together as is for 5 s, so a phrase only by varispeed
        let near = plan(analysed(accented(120, 20, 1)), analysed(accented(121.2, 12, 0)))
        let nearBar = 4 * 60 / 121.2
        #expect(near.warp != nil && abs(seconds(Double(near.frames)) - 4 * nearBar) <= nearBar / 2, "\(near)")
    }

    @Test func meetsByVarispeedWhereSingingRulesOutEveryBeatAsIs() {
        // 1.25% apart, together as is for 4 s: some shorter blends the singing allows land on no beat as is, but on
        // one sped up.
        let tail = analysed(fadedClicks(120))
        let intro = analysed(clicks(121.5, from: 0.05, for: 12))
        #expect(plan(tail, intro).warp == nil, "as is where it can")
        let warped = (0..<50).count { plan(tail, intro, voices: voices(0, 1.5 + 0.01 * Double($0))).warp != nil }
        #expect(warped > 0, "never sped up")
    }

    @Test func shortensABlendSoTheIncomingSingsAfterTheOutgoing() {
        let tail = analysed(noise(20, fadeOut))
        let intro = analysed(noise(12) { _ in 1 })
        #expect(plan(tail, intro, voices: voices(9, 1)).frames == plan(tail, intro).frames)
        let mix = plan(tail, intro, voices: voices(4, 1))
        #expect(seconds(Double(mix.frames)) == 4 + 1 + Automix.sungSlackSeconds)
        let blended = if case .blend = mix.style { true } else { false }
        #expect(blended, "\(mix)")
        // Too close to part, so swept with the overlap kept short.
        let close = plan(tail, intro, voices: voices(0, 0.5))
        let swept = if case .sweep(skew: true) = close.style { true } else { false }
        #expect(swept, "\(close)")
        #expect(seconds(Double(close.frames)) == Automix.minSeconds)
    }

    @Test func shortensABlendOnTheBeat() {
        let tail = analysed(fadedClicks(124))
        let mix = plan(tail, analysed(clicks(124, from: 0.05, for: 12)), voices: voices(5, 1))
        let length = seconds(Double(mix.frames))
        #expect((7.0...7.5).contains(length), "\(mix)")
        let start = seconds(Double(tail.frames)) - length
        #expect(offGrid(start + 0.05, 0.21, 60 / 124.0) < 0.003, "\(mix)")
    }
}
