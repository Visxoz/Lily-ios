import Foundation
import Testing
@testable import YTMAudio

extension AutomixLandingTests {
    private func plan(_ tail: Automix.Analysis, _ intro: Automix.Analysis, room: Double = 30) -> (mix: Automix.Mix, voices: Automix.Voices) {
        let voices = heardVoices(tail, intro)
        return (Automix.plan(tail: tail, intro: intro, rate: rate, room: Int(room * rate), voices: voices), voices)
    }

    /// Whether `frame` lies within one of `seconds`
    private func near(_ frame: Int?, _ seconds: Double) -> Bool {
        frame.map { abs(Double($0) - seconds * rate) <= 1 } ?? false
    }

    /// Where a drop lands in the tail, with its lead-in and rise, nil for any other style
    private func landing(_ mix: Automix.Mix) -> (frame: Int, at: Int, rise: Int)? {
        guard case .drop(let at, let rise) = mix.style, mix.decks == nil else { return nil }
        return (mix.start + at, at, rise)
    }

    @Test(arguments: [(120.0, 160.0), (120, 90), (128, 97), (174, 128), (87, 120)])
    func landsTheFirstDownbeatOnAnOutgoingDownbeat(out: Double, next: Double) throws {
        // Further apart than any clock meets, 4:3 among them, so each plays as it is
        let tail = try window(bpm: out, bar: 0.31)
        let (mix, _) = plan(tail, try window(bpm: next, bar: 0.87))
        let drop = try #require(landing(mix), "\(mix)")
        let bar = 4 * 60 * rate / out
        #expect(near(drop.at, 0.87) && drop.rise == drop.at, "the lead-in to its first downbeat, \(mix)")
        #expect(offGrid(Double(drop.frame), 0.31 * rate, bar) <= 1, "\(mix)")
        // The outgoing's last whole bar is washed, and none of it skipped
        let wash = Double(tail.frames - drop.frame)
        #expect(wash > bar - 2 && wash < 2 * bar && mix.start + mix.frames == tail.frames, "\(mix)")
    }

    @Test(arguments: [(70.0, 8.0), (72.8, 9), (74.6, 9)])
    func landsOnTheSameBarAtAnySampleRate(bpm: Double, bars: Double) throws {
        // The end right on a bar line, where the rounding once fell a bar apart between the two rates
        let (tail, intro) = (try window(bpm: bpm, bar: 30 - bars * 240 / bpm), try window(bpm: nil))
        let washes = try [rate, 44_100].map { other in
            let (out, next) = (tail.scaled(by: other / rate), intro.scaled(by: other / rate))
            let mix = Automix.plan(tail: out, intro: next, rate: other, room: out.frames, voices: heardVoices(out, next, rate: other))
            return Double(out.frames - (try #require(landing(mix), "\(mix)")).frame) / other
        }
        #expect(abs(washes[0] - 240 / bpm) < 0.001 && abs(washes[1] - washes[0]) < 0.001, "\(washes)")
    }

    @Test func landsOnABeatWhereNoDownbeatFollowsTheLastWord() throws {
        let intro = try window(bpm: 160)
        let beat = rate / 2
        // No bars heard, so the beat a bar from the end
        let (unbarred, _) = plan(try window(bar: 0.2, barred: false), intro)
        let any = try #require(landing(unbarred), "\(unbarred)")
        #expect(offGrid(Double(any.frame), 0.2 * rate, beat) <= 1 && near(any.frame, 27.7), "\(unbarred)")
        // Sung until 1.2 s before the end with the last downbeat at 28.5 s, so the beat at 29 s
        let tail = try window(bar: 0.5, words: [20..<28.8])
        let (late, voices) = plan(tail, intro)
        let drop = try #require(landing(late), "\(late)")
        #expect(near(drop.frame, 29), "\(late)")
        #expect(Double(tail.frames - drop.frame) <= (try #require(voices.quietTail)), "past the last word")
    }

    @Test func givesUpADownbeatThatLeavesASliverForABeat() throws {
        let intro = try window(bpm: 160)
        // The last downbeat 0.3 s from the end and the one before it sung over, so the beat 1.8 s from the end
        let (sliver, _) = plan(try window(bar: 1.7, words: [20..<27.8]), intro)
        #expect(near(landing(sliver)?.frame, 28.2), "\(sliver)")
        // One 1.1 s from the end is kept, though a beat would leave 1.6 s
        let (kept, _) = plan(try window(bar: 0.9, words: [20..<28.3]), intro)
        #expect(near(landing(kept)?.frame, 28.9), "\(kept)")
    }

    @Test func bringsASungOpeningUpUnderTheOutgoingsLastBar() throws {
        let tail = try window(words: [18..<26])
        let (mix, voices) = plan(tail, try window(bpm: 160, bar: 1, words: [0..<3]))
        let drop = try #require(landing(mix), "\(mix)")
        #expect(voices.pickup && near(drop.at, 1) && drop.rise == Int(0.3 * rate), "up within the pickup fade's 0.3 s, \(mix)")
        #expect(offGrid(Double(drop.frame), 0, 2 * rate) <= 1, "its downbeat on an outgoing one, \(mix)")
        // The opening word is heard from the lead-in's start, so that too follows the outgoing's last
        #expect(Double(tail.frames - mix.start) <= (try #require(voices.quietTail)), "\(mix)")
        #expect(try #require(voices.singing).clash(start: Double(mix.start), frames: Double(mix.frames), decks: nil) == false)
    }

    @Test func keepsAWordInTheLeadInAfterTheOutgoingsLast() throws {
        // Sung until 2.5 s before the end, so a lead-in of a second starts there and lands on the beat after
        let sung = try window(words: [18..<27.5])
        let (pickup, _) = plan(sung, try window(bpm: 160, bar: 1, words: [0..<3]))
        #expect(near(pickup.start, 27.5) && near(landing(pickup)?.frame, 28.5), "\(pickup)")
        // A first word 0.6 s into a lead-in of 1.5 s, the last 2.1 s from the end
        let tail = try window(words: [20..<27.9])
        let (mix, voices) = plan(tail, try window(bpm: 90, bar: 1.5, words: [0.6..<3]))
        let drop = try #require(landing(mix), "\(mix)")
        #expect(!voices.pickup && near(drop.at, 1.5) && near(drop.rise, 0.6) && near(drop.frame, 29), "up by its first word, \(mix)")
        #expect(Double(mix.start) + 0.6 * rate >= Double(tail.frames) - (try #require(voices.quietTail)), "\(mix)")
    }

    @Test func startsTheIncomingSoonerWhereTheLastWordLeavesACut() throws {
        // Sung until 0.7 s before the end, so the last beat alone is washed
        let tail = try window(words: [20..<29.3])
        // A bar of the incoming's own plays under the last words, its second downbeat on that beat
        let (barred, _) = plan(tail, try window(bpm: 160))
        let second = try #require(landing(barred), "\(barred)")
        #expect(near(second.at, 1.5) && second.rise == second.at && near(second.frame, 29.5), "\(barred)")
        // With no beat it comes up over the outgoing's last bar
        let (beatless, _) = plan(tail, try window(bpm: nil))
        #expect(near(landing(beatless)?.at, 2) && near(landing(beatless)?.frame, 29.5), "\(beatless)")
        // No sooner than keeps its first word after the outgoing's last
        for intro in [try window(bpm: 160, words: [1..<3]), try window(bpm: nil, words: [1..<3]), try window(bpm: 160, words: [0..<3])] {
            let (mix, _) = plan(tail, intro)
            let first = intro.cues?.opensWithSinging == true ? 0 : rate
            #expect(near(landing(mix)?.frame, 29.5) && Double(mix.start) + first >= 29.3 * rate - 1, "\(mix)")
        }
    }

    @Test func keepsTheOldHandoverWhereTheOutgoingIsSungToItsLastBeat() throws {
        let tail = try window(words: [20..<29.8])
        // A sung opening still fades in briefly at the very end
        let (sung, _) = plan(tail, try window(bpm: 160, words: [0..<3]))
        #expect(landing(sung) == nil && sung.frames < Int(rate) && sung.start + sung.frames == tail.frames, "\(sung)")
        if case .fade(.equalPower) = sung.style {} else { Issue.record("expected the short fade, \(sung)") }
        // And an instrumental one is swept in under the last line
        let (swept, _) = plan(tail, try window(bpm: 160))
        if case .sweep(skew: false) = swept.style {} else { Issue.record("expected a sweep, \(swept)") }
        #expect(swept.start + swept.frames == tail.frames)
    }

    @Test func washesAFadeOutFromWhereItRecedesAndCoversAQuietBuild() throws {
        var tail = try window(fade: 12)
        // 15 dB down over its last 10 s
        tail.energy = Data(repeating: 200, count: 80) + Data(repeating: 170, count: 40)
        let faded = try #require(landing(plan(tail, try window(bpm: 160)).mix))
        #expect(near(faded.frame, 20))
        // With no levels yet, over all of the fade the room holds
        tail.energy = nil
        #expect(near(landing(plan(tail, try window(bpm: 160)).mix)?.frame, 18))
        // A build of 7 s after a lead-in of half a second, so the downbeat 8 s from the end
        var (loud, quiet) = (try window(), try window(bpm: 160, bar: 0.5, build: 7))
        let (built, _) = plan(loud, quiet)
        #expect(near(landing(built)?.frame, 22) && near(built.frames, 8.5), "\(built)")
        // Detuned keys are heard together over the last bar alone
        (loud.tone, quiet.tone) = (keyTone(0), keyTone(0, cents: 45))
        #expect(near(landing(plan(loud, quiet).mix)?.frame, 28))
    }

    @Test func startsAQuietOpeningSoonerSoNoHoleIsLeft() throws {
        // The outgoing stops 3 s before its window ends, the incoming 30 dB down for its first 4 s
        var (tail, intro) = (try window(), try window(bpm: 160, build: 4))
        tail.energy = Data(repeating: 200, count: 108) + Data(repeating: 110, count: 12)
        intro.energy = Data(repeating: 140, count: 16) + Data(repeating: 200, count: 104)
        let (mix, _) = plan(tail, intro)
        let drop = try #require(landing(mix), "\(mix)")
        // Its whole bars play under the outgoing, and it is loud by the time that stops
        #expect(offGrid(Double(drop.at), 0, 1.5 * rate) <= 1 && offGrid(Double(drop.frame), 0, rate / 2) <= 1, "\(mix)")
        #expect(Double(mix.start) + 4 * rate <= 27.25 * rate && tail.frames - drop.frame >= Int(rate / 2), "\(mix)")
        // Detuned keys stay where they are heard together least
        var keyed = (tail, intro)
        (keyed.0.tone, keyed.1.tone) = (keyTone(0), keyTone(0, cents: 45))
        #expect(plan(keyed.0, keyed.1).mix.frames <= Int(2 * rate), "over the last bar alone")
        // Not where it is sung over, as its first word follows the outgoing's last
        intro = try window(bpm: 160, build: 4, words: [1..<4])
        intro.energy = Data(repeating: 140, count: 16) + Data(repeating: 200, count: 104)
        tail = try window(words: [20..<27])
        tail.energy = Data(repeating: 200, count: 108) + Data(repeating: 110, count: 12)
        let (late, voices) = plan(tail, intro)
        let quiet = try #require(voices.quietTail)
        #expect(landing(late) != nil && Double(late.start) + rate >= Double(tail.frames) - quiet - 1, "\(late)")
    }

    @Test func movesNoDropThatLeavesNoHole() throws {
        // Loud from end to end, so two beats clash but nothing is missing, and a cut is no cure
        for (bar, words) in [(0.31, []), (0, [20..<29.3])] as [(Double, [Range<Double>])] {
            var (tail, intro) = (try window(bar: bar, words: words), try window(bpm: 160))
            let (usual, _) = plan(tail, intro)
            (tail.energy, intro.energy) = (Data(repeating: 200, count: 120), Data(repeating: 200, count: 120))
            let (levelled, _) = plan(tail, intro)
            #expect(landing(usual) != nil && levelled.start == usual.start && levelled.frames == usual.frames, "\(levelled) from \(usual)")
        }
    }

    @Test func keepsADropWithinTheRoomAndHalfAShortSong() throws {
        let (tail, intro) = (try window(), try window(bpm: 160, bar: 0.5))
        // 0.4 s holds no lead-in, 1 s a beat after it, 3 s a bar
        for (room, wash) in [(0.4, nil), (1, 0.5), (3, 2), (30, 2)] as [(Double, Double?)] {
            let (mix, _) = plan(tail, intro, room: room)
            #expect(mix.start >= tail.frames - Int(room * rate) && mix.frames <= Int(room * rate) && mix.start + mix.frames == tail.frames, "\(mix)")
            #expect(landing(mix).map { (Double(tail.frames - $0.frame) / rate * 100).rounded() / 100 } == wash, "\(room) s: \(mix)")
        }
        let (brief, _) = plan(tail, try window(bpm: 160, bar: 0.5, seconds: 4))
        #expect(landing(brief) != nil && brief.frames <= Int(2 * rate), "half a short intro, \(brief)")
        let short = try window(seconds: 10)
        let (ending, _) = plan(short, try window(bpm: 160, bar: 0.5, build: 9))
        #expect(landing(ending) != nil && ending.frames <= short.frames / 2 && ending.start + ending.frames == short.frames, "\(ending)")
    }

    @Test func startsAnIncomingWithNoBeatOnTheOutgoingDownbeat() throws {
        let (mix, _) = plan(try window(bar: 0.5), try window(bpm: nil))
        let drop = try #require(landing(mix), "\(mix)")
        #expect(drop.at == 0 && drop.rise == 0 && near(drop.frame, 26.5), "\(mix)")
    }

    @Test func blendsOverEightSecondsWhereTheOutgoingKeepsNoBeat() throws {
        let tail = try window(bpm: nil)
        let (mix, _) = plan(tail, try window(bpm: 160))
        if case .blend(trade: nil) = mix.style {} else { Issue.record("expected a plain blend, \(mix)") }
        #expect(mix.frames == Int(8 * rate) && mix.start + mix.frames == tail.frames, "\(mix)")
    }
}

extension AutomixTests {
    /// A drop landing 0.3 s into a second, the lead-in rising all the way to it
    private var dropped: (frames: Int, at: Int, style: Automix.Style) { (48_000, 14_400, .drop(at: 14_400, rise: 14_400)) }
    /// The frames the bass swaps over, ending on the landing
    private var edge: Int { Int(0.01 * Fixtures.rate) }

    @Test func dropNeverPlaysTwoBassLinesTogether() {
        let (frames, at, style) = dropped
        let silence = [Float](repeating: 0, count: frames)
        let low = tone(60, frames: frames)
        let incoming = mixedLeft(low, silence, style: style)
        let outgoing = mixedLeft(silence, low, style: style)
        let level = { (samples: [Float], centre: Int) in self.envelope(samples, hz: 60, at: centre) { _ in 1 } }
        // Either side of the swap, never both above -12 dB
        for centre in stride(from: 800, to: frames - 800, by: 400) where abs(centre - at) > 1_200 {
            #expect(min(level(incoming, centre), level(outgoing, centre)) < 0.25, "at \(centre)")
        }
        #expect(level(outgoing, at - 4_000) > 0.99 && level(incoming, at - 4_000) < 0.05, "the outgoing's until the landing")
        #expect(level(incoming, at + 4_000) > 0.99 && level(outgoing, at + 4_000) < 0.05, "the incoming's from it")
        // In phase, the two hold at one through the swap itself
        let both = mixedLeft(low, low, style: style)
        #expect(abs(level(both, at - edge / 2) - 1) < 0.1)
    }

    @Test func dropLandsTheIncomingWholeAndWashesTheOutgoingAway() {
        let (frames, at, style) = dropped
        let silence = [Float](repeating: 0, count: frames)
        let song = (0..<frames).map { sin(Float($0) * 0.01) + 0.3 * cos(Float($0) * 0.37) }
        let new = mixedLeft(song, silence, style: style)
        #expect(new[0] == 0 && new[at...].elementsEqual(song[at...]), "whole from the landing")
        let (mid, high) = (tone(1_000, frames: frames), tone(4_000, frames: frames))
        let old = mixedLeft(silence, mid, style: style)
        #expect(old[..<(at - edge)].elementsEqual(mid[..<(at - edge)]), "dry until it gives up its bass")
        let fall = { (i: Int) in Automix.equalPower(Float(i - at) / Float(frames - at)).fall }
        let wash = { (share: Double) in at + Int(Double(frames - at) * share) }
        let early = envelope(old, hz: 1_000, at: wash(0.25), gain: fall)
        let late = envelope(mixedLeft(silence, high, style: style), hz: 4_000, at: wash(0.75), gain: fall)
        #expect(early > 0.9 && late < 0.05, "low-passed as it goes, 1 kHz at \(early) then 4 kHz at \(late)")
        #expect((old.suffix(48).map(abs).max() ?? 1) < 0.01, "gone by the end")
    }

    @Test func dropBringsASungOpeningUpWithinItsRise() {
        let (frames, at, rise) = (96_000, 48_000, 14_400)
        let word = tone(1_000, frames: frames)
        let silence = [Float](repeating: 0, count: frames)
        let style = Automix.Style.drop(at: at, rise: rise)
        let heard = mixedLeft(word, silence, style: style)
        let third = envelope(heard, hz: 1_000, at: rise / 3) { _ in 1 }
        #expect(third > 0.45 && third < 0.55, "half gain a third of the way in, at \(third)")
        #expect(envelope(heard, hz: 1_000, at: rise + 480) { _ in 1 } > 0.98, "up well before the landing")
        let old = mixedLeft(silence, word, style: style)
        #expect(old[..<(at - edge)].elementsEqual(word[..<(at - edge)]), "under the outgoing as it was")
    }

    @Test func dropsWithoutAClickAndRecoversFromBadInput() {
        let (frames, at, _) = dropped
        let silence = [Float](repeating: 0, count: frames)
        // The sharpest bend between three frames, which a 200 Hz tone's own curve keeps under 0.001
        let bend = { (out: [Float]) in zip(zip(out, out.dropFirst()), out.dropFirst(2)).map { abs($1 - 2 * $0.1 + $0.0) }.max() ?? 1 }
        for style in [Automix.Style.drop(at: at, rise: at), .drop(at: at, rise: 4_800), .drop(at: 0, rise: 0)] {
            // At full scale in the band that swaps, from wherever in its cycle the swap finds it
            for (hz, turn) in [(100, 0), (100, 3), (100, 4), (100, 7), (200, 1), (200, 2), (200, 5), (200, 6)] as [(Float, Float)] {
                let signal = tone(hz, frames: frames, phase: turn * .pi / 8)
                #expect(bend(mixedLeft(silence, signal, style: style)) < 0.005, "outgoing at \(hz) Hz, \(style)")
                #expect(bend(mixedLeft(signal, silence, style: style)) < 0.005, "incoming at \(hz) Hz, \(style)")
            }
        }
        var bad = [Float](repeating: 0.25, count: 256)
        bad[10] = .nan
        let good = [Float](repeating: 0.25, count: 256)
        let mixer = Automix.Mixer(frames: 768, style: .drop(at: 100, rise: 100), rate: Fixtures.rate)
        _ = mixer.mixed(StereoBuffer(bad), StereoBuffer(bad), at: 0)
        let after = mixer.mixed(StereoBuffer(good), StereoBuffer(good), at: 256)
        #expect(after.left.allSatisfy(\.isFinite) && after.right.allSatisfy(\.isFinite))
    }
}
