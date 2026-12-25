import Foundation
import Testing
@testable import YTMAudio

struct AutomixLandingTests {
    let rate = Fixtures.rate

    /// A window as kept on disk, `seconds` long, its beat at `bpm` with the first downbeat `bar` seconds in
    func window(
        bpm: Double? = 120, bar: Double = 0, barred: Bool = true, fade: Double = 0, build: Double = 0,
        words: [Range<Double>] = [], phrases: [Double] = [], bass: Bool = false, seconds: Double = 30
    ) throws -> Automix.Analysis {
        let json = #"{"frames":\#(Int(seconds * rate)),"bass":\#(bass),"outro":\#(fade * rate),"build":\#(build * rate),"endsLoud":false}"#
        var window = try JSONDecoder().decode(Automix.Analysis.self, from: Data(json.utf8))
        if let bpm {
            let period = 60 * rate / bpm, downbeat = bar * rate
            window.beats = Automix.Beats(
                period: period, first: downbeat.truncatingRemainder(dividingBy: period), downbeat: barred ? downbeat : nil
            )
        }
        window.cues = MusicCues(seconds: seconds, vocals: words, bass: [], drums: [], phrases: phrases, confidentOpening: true)
        window.voice = window.cues?.voice(rate: rate, frames: window.frames)
        return window
    }

    /// Both windows' voices as their cues heard them, with no lyrics
    func heardVoices(_ tail: Automix.Analysis, _ intro: Automix.Analysis, rate: Double = Fixtures.rate) -> Automix.Voices {
        Automix.Voices(Sung(), tail: tail, intro: intro, tailEnd: Double(tail.frames) / rate, introStart: 0, rate: rate)
    }

    /// The blend on one clock within `room` seconds, nil where none fits
    func blend(
        _ tail: Automix.Analysis, _ intro: Automix.Analysis, room: Double = 30, gain: Float = 1, heard: Automix.Harmony = .unknown,
        rate: Double = Fixtures.rate
    ) -> Automix.Synced? {
        Automix.synced(
            tail: tail, intro: intro, rate: rate, room: Int(room * rate), voices: heardVoices(tail, intro, rate: rate), heard: heard,
            gainRatio: gain
        )
    }

    private func choose(
        _ tail: Automix.Analysis, _ intro: Automix.Analysis, room: Double = 30, gain: Float = 1, heard: Automix.Harmony = .unknown
    ) throws -> Automix.Synced {
        try #require(blend(tail, intro, room: room, gain: gain, heard: heard))
    }

    @Test func followsTwoMeasuredPhraseEdgesWithoutAddingStretch() throws {
        var tail = try window(phrases: [18])
        var intro = try window(phrases: [12])
        tail.energy = Data(repeating: 200, count: 120)
        #expect(try choose(tail, intro).start == Int(14 * rate))
        intro.energy = tail.energy
        #expect(try choose(tail, intro).start == Int(14 * rate))
        tail.loudDB = -10
        intro.loudDB = -18
        #expect(try choose(tail, intro).start == Int(14 * rate))
        #expect(try choose(tail, intro, gain: 2).start == Int(18 * rate))
        intro.loudDB = tail.loudDB
        let found = try choose(tail, intro)
        #expect(found.start == Int(18 * rate) && found.frames == Int(12 * rate))
        #expect(found.stretched == nil)
        tail.energy?[71] = 140
        tail.energy?[72] = 140
        #expect(try choose(tail, intro).start == Int(14 * rate))
    }

    @Test func keepsTheLastBarWhenAFractionalBeatLandsAtTheEnd() throws {
        var tail = try window(bpm: 104)
        var intro = try window(bpm: 104, phrases: [23.1])
        tail.energy = Data(repeating: 200, count: 120)
        intro.energy = tail.energy
        let blend = try choose(tail, intro)
        #expect(blend.frames == Int((40 * 60 * rate / 104).rounded()))
        #expect(blend.start + blend.frames == tail.frames)
    }

    @Test func keepsAnExactLastBarWithAFractionalPickup() throws {
        var tail = try window(bpm: 75.1)
        let period = 60 * rate / 75.1
        tail.beats = Automix.Beats(period: period, first: 0.55 * period, downbeat: 1.55 * period)
        let mix = try choose(tail, window(bpm: 75.1))
        #expect(mix.start + mix.frames == tail.frames)
    }

    @Test func roundsTheIncomingClockToTheLastAvailableSample() throws {
        let mix = try choose(window(bpm: 71), window(bpm: 64))
        let decks = try #require(mix.stretched?.decks)
        #expect(decks.incoming.songFrames(Double(mix.frames)).rounded() == 30 * rate)
    }

    @Test func roundsDownbeatsToTheNearestSampleBeforeCheckingTheEnd() throws {
        var tail = try window()
        let intro = try window()
        for offset in [0.4, 0.5] {
            tail.beats = Automix.Beats(period: rate / 2, first: offset, downbeat: offset)
            let mix = try choose(tail, intro)
            let skipped = offset < 0.5 ? 0 : Int(2 * rate) - 1
            #expect(mix.start + mix.frames == tail.frames - skipped)
        }
    }

    @Test func appliesTheTrimLimitOnTheSameGridAsTheDecoder() throws {
        var tail = try window(fade: 2, phrases: [12])
        let intro = try window(phrases: [16])
        tail.energy = Data(repeating: 200, count: 112) + Data(repeating: 130, count: 8)
        for shift in [0.25, 0.75] {
            tail.beats = Automix.Beats(period: rate / 2, first: rate / 2 - shift, downbeat: 2 * rate - shift)
            let mix = try choose(tail, intro)
            #expect(mix.start == (shift < 0.5 ? Int(12 * rate) : Int(14 * rate) - 1))
            let ramp = try choose(tail, window(bpm: 112))
            let decks = try #require(ramp.stretched?.decks)
            #expect(ramp.start == mix.start)
            #expect(ramp.start + decks.outgoing.song(at: ramp.frames) >= Int(28 * rate))
        }
    }

    @Test func stretchesOnlyBeyondTheAllowedDrift() throws {
        let tail = try window(bpm: 128)
        #expect(try choose(tail, window(bpm: 128.4)).stretched == nil)
        #expect(try choose(tail, window(bpm: 128.401)).stretched != nil)
    }

    @Test func acceptsExactTempoLimitsButRejectsWiderGaps() throws {
        func fits(_ out: Double, _ next: Double, room: Double) throws -> Bool {
            try blend(window(bpm: out), window(bpm: next), room: room) != nil
        }
        // 2 bars up to 10 BPM apart and 4 up to 30
        #expect(try fits(117, 127, room: 5))
        #expect(try !fits(117, 127.001, room: 5))
        #expect(try fits(117, 147, room: 10))
        #expect(try !fits(117, 147.001, room: 10))
        #expect(try fits(100, 130, room: 30))
        #expect(try !fits(100, 130.001, room: 30))
    }

    @Test func takesFourSteeperBarsWhenALongerPhraseWouldBuryTheFirstWord() throws {
        var tail = try window(phrases: [18])
        var intro = try window(bpm: 132, words: [4.2..<8], phrases: [10.9])
        tail.energy = Data(repeating: 200, count: 120)
        intro.energy = tail.energy
        tail.loudDB = -10
        intro.loudDB = tail.loudDB
        let mix = try choose(tail, intro)
        #expect(mix.start == Int(22 * rate))
        let (clock, decks) = try #require(mix.stretched)
        #expect(clock.end == 16 && clock.rampTo - clock.rampFrom == 12)
        // The first word comes in the louder half of the fade-in, where the 6 bars between both phrase edges bury it
        #expect(decks.incoming.playedFrames(4.2 * rate) >= Double(mix.frames) / 2)
    }

    @Test func keepsAGentlerPhraseWhileNoWordIsUnderHalfGain() throws {
        // 12 BPM apart, 8 bars hold a gentle ramp and 4 only one of 4 BPM a bar
        let tail = try window()
        let late = try choose(tail, window(bpm: 132, words: [8..<10]))
        #expect(late.start == Int(14 * rate) && sizes(late.layout) == [1, 5, 2])
        // A first word under half gain gives up the 8 bars
        let early = try choose(tail, window(bpm: 132, words: [4.2..<8]))
        #expect(early.start == Int(22 * rate) && sizes(early.layout) == [0, 3, 1])
    }

    @Test func keepsAGentlePhraseOverASteeperRampHoweverItScores() throws {
        // 18 BPM apart, 4 bars straight in would land on both phrase edges, but 8 hold a ramp of 3 BPM a bar
        var tail = try window(phrases: [22])
        var intro = try window(bpm: 138, phrases: [6.96])
        tail.energy = Data(repeating: 200, count: 120)
        intro.energy = tail.energy
        let marked = try choose(tail, intro)
        #expect(marked.start == Int(14 * rate) && sizes(marked.layout) == [1, 6, 1])
        // Nor do they give way for a first word under half gain, only where they don't fit
        let early = try window(bpm: 138, words: [4.2..<8])
        #expect(sizes(try choose(window(), early).layout) == [1, 6, 1])
        #expect(sizes(try choose(window(), early, room: 9).layout) == [0, 3, 1])
        // Nor do 2 bars on the bar, 9 BPM apart, come before 4 gentler ones on the beat where those miss the bar
        let short = try choose(window(bar: 0.2), window(bpm: 129, bar: 0.1), room: 9)
        #expect(short.landing == .beat && sizes(short.layout) == [1, 2, 1])
    }

    @Test func keepsASungVoiceWithinAFifthOfItsOwnSpeed() throws {
        func layout(_ out: Double, _ last: [Range<Double>], _ next: Double, _ first: [Range<Double>]) throws -> [Int]? {
            try blend(window(bpm: out, words: last), window(bpm: next, words: first)).map { sizes($0.layout) }
        }
        // 100 into 130 BPM has the outgoing a fifth fast two thirds through 8 bars, so its last word must be over by then
        #expect(try layout(100, [], 130, []) == [1, 6, 1])
        #expect(try layout(100, [10..<20], 130, []) == [1, 6, 1])
        #expect(try layout(100, [10..<26], 130, []) == nil)
        // And 130 into 100 the incoming a fifth fast a third through them, so its first word waits, or meets 4 bars' ramp later on
        #expect(try layout(130, [], 100, [8..<12]) == [1, 6, 1])
        #expect(try layout(130, [], 100, [5..<9]) == [0, 3, 1])
        // A voice under half gain may stray further, the outgoing's in the last third and the incoming's in the first
        #expect(try layout(100, [26..<28], 130, []) == [1, 6, 1])
        #expect(try layout(130, [], 100, [2..<4]) == [1, 6, 1])
        // With no cues to place the words, the incoming counts as sung from its first
        var unheard = try window(bpm: 100)
        (unheard.cues, unheard.voice) = (nil, .sung(first: 5 * rate, last: 9 * rate))
        #expect(try blend(window(bpm: 130), unheard).map { sizes($0.layout) } == [0, 3, 1])
        // And the outgoing up to its last
        var unread = try window(bpm: 100)
        (unread.cues, unread.voice) = (nil, .sung(first: 10 * rate, last: 26 * rate))
        #expect(try blend(unread, window(bpm: 130)) == nil)
    }

    @Test func runsKeysApartPastFourBarsOnlyOverABassTradeThatHolds() throws {
        var tail = try window(bass: true)
        var intro = try window(bpm: 124, bass: true)
        tail.tone = keyTone(0)
        intro.tone = keyTone(1)
        func planned() -> (bars: Int, traded: Bool) {
            let mix = Automix.plan(tail: tail, intro: intro, rate: rate, room: tail.frames, voices: heardVoices(tail, intro))
            guard mix.decks != nil, case .blend(let trade) = mix.style else { return (0, false) }
            // Bars of about 2 s
            return (Int((Double(mix.frames) / (2 * rate)).rounded()), trade != nil)
        }
        let bass = { (tail: Range<Double>) in MusicCues(seconds: 30, vocals: [], bass: [tail], drums: [], phrases: []) }
        (tail.cues, intro.cues) = (bass(0..<30), bass(0..<30))
        #expect(planned() == (8, true))
        // The outgoing's bass gone before the trade leaves both keys the whole low end, so 4 bars as with none to trade
        tail.cues = bass(0..<16)
        #expect(planned() == (4, false))
        // Nor do they fall back to 8 bars 20 BPM apart, where 4 only fit straight in over a steeper ramp
        intro.beats = Automix.Beats(period: 60 * rate / 140, first: 0, downbeat: 0)
        #expect(blend(tail, intro, heard: .apart).map { sizes($0.layout) } == [0, 3, 1])
        tail.cues = bass(0..<30)
        #expect(blend(tail, intro, heard: .apart).map { sizes($0.layout) } == [1, 6, 1])
    }

    @Test func bringsAQuietOpeningWordForwardOnAMarkedBar() throws {
        var tail = try window(bpm: 80, fade: 3, words: [13.3..<19.3], phrases: [21])
        var intro = try window(bpm: 74.55, bar: 3.1, words: [4.7..<8.7], phrases: [12.8])
        tail.energy = Data(repeating: 200, count: 108) + Data(repeating: 150, count: 12)
        intro.energy = Data(repeating: 200, count: 120)
        let prior = try choose(tail, intro)
        tail.loudDB = -10
        intro.loudDB = tail.loudDB
        let marked = try choose(tail, intro)
        #expect(marked.landing == .bar && marked.start == prior.start + Int(3 * rate))
        #expect(marked.frames + Int(3 * rate) == prior.frames)
    }

    @Test func keepsABetterBeatWhenTheMarkedBarWouldBuryTheLastWord() throws {
        var tail = try window(bpm: 138.6, bar: 0.61, fade: 1.75, words: [19.4..<25.4], phrases: [23.1])
        var intro = try window(bpm: 147.8, bar: 1.49, words: [5.8..<9.8], phrases: [6.4])
        tail.energy = Data(repeating: 200, count: 113) + Data(repeating: 150, count: 7)
        intro.energy = Data(repeating: 200, count: 120)
        tail.loudDB = -10
        intro.loudDB = tail.loudDB
        #expect(try choose(tail, intro, heard: .apart).landing == .beat)
    }

    @Test func checksTheFinalAccentOnTheBarThatWasScored() throws {
        var tail = try window(bar: 1.5, fade: 1, words: [25..<27], phrases: [23.5])
        var intro = try window(bpm: 118.86, bar: 120 / 118.86, build: 6, phrases: [7.1])
        tail.energy = Data(repeating: 200, count: 119) + Data([150])
        tail.energy?[87] = 152
        intro.energy = Data(repeating: 200, count: 120)
        tail.loudDB = -10
        intro.loudDB = tail.loudDB
        #expect(try choose(tail, intro, heard: .apart).landing == .beat)
    }

    @Test func checksMarginalPhraseMatchesOnTheActualStretchClock() throws {
        var tail = try window()
        var intro = try window(phrases: [11.8])
        tail.energy = Data(repeating: 200, count: 120)
        intro.energy = tail.energy
        tail.loudDB = -10
        intro.loudDB = tail.loudDB
        // Six bars end just outside one cue tick. Rounding the ramp puts the closer case back inside.
        for offset in [0.125, 0.875] {
            intro.beats = Automix.Beats(period: (11.9 * rate + offset) / 24, first: 0, downbeat: 0)
            let mix = try choose(tail, intro)
            #expect(mix.start == Int((offset < 0.5 ? 18 : 14) * rate))
        }
    }

    @Test func movesBassOutOfAnInstrumentalFadeButLeavesOpeningWordsAlone() throws {
        var tail = try window(fade: 9, bass: true)
        var intro = try window(bass: true)
        tail.cues = MusicCues(seconds: 30, vocals: [], bass: [0..<30], drums: [], phrases: [])
        intro.cues = MusicCues(seconds: 30, vocals: [], bass: [0..<30], drums: [6..<30], phrases: [])
        tail.energy = Data(repeating: 200, count: 43) + Data(repeating: 184, count: 17)
        func handoff(_ lyrics: Sung) -> Int? {
            let voices = Automix.Voices(lyrics, tail: tail, intro: intro, tailEnd: 30, introStart: 0, rate: rate)
            let mix = Automix.plan(tail: tail, intro: intro, rate: rate, room: tail.frames, voices: voices)
            guard case .blend(let trade?) = mix.style else { return nil }
            return trade.at + trade.length
        }
        #expect(handoff(Sung()) == Int(6 * rate))
        #expect(handoff(Sung(next: [12..<13])) == Int(8 * rate))
        #expect(handoff(Sung(current: [18..<19])) == Int(8 * rate))
        intro.cues = MusicCues(seconds: 30, vocals: [12..<13], bass: [0..<30], drums: [6..<30], phrases: [])
        intro.voice = intro.cues?.voice(rate: rate, frames: intro.frames)
        #expect(handoff(Sung()) == Int(8 * rate))
        intro.cues = nil
        intro.voice = nil
        #expect(handoff(Sung()) == Int(4 * rate))
    }

    @Test func keepsTheOriginalLevelLimitAcrossSuccessivePhraseMatches() throws {
        var tail = try window(phrases: [20, 24])
        var intro = try window(phrases: [10])
        tail.energy = Data(repeating: 200, count: 120)
        intro.energy = tail.energy
        tail.loudDB = -10
        intro.loudDB = tail.loudDB
        for i in 95...96 { tail.energy?[i] = 196 }
        for i in 79...80 { tail.energy?[i] = 192 }
        #expect(try choose(tail, intro).start == Int(24 * rate))
        for i in 79...80 { tail.energy?[i] = 194 }
        #expect(try choose(tail, intro).start == Int(20 * rate))
    }

    @Test func keepsWordsOutOfALongerPhraseBlend() throws {
        var tail = try window(phrases: [10])
        var intro = try window(words: [11..<12], phrases: [20])
        tail.energy = Data(repeating: 200, count: 120)
        intro.energy = tail.energy
        #expect(try choose(tail, intro).start == Int(14 * rate))
        intro = try window(phrases: [20])
        intro.energy = tail.energy
        #expect(try choose(tail, intro).start == Int(10 * rate))
        tail = try window(words: [17..<18], phrases: [10])
        tail.energy = intro.energy
        #expect(try choose(tail, intro).start == Int(14 * rate))
    }

    @Test func comparesPickupLevelsOnlyWithMeasuredReferencesAndEnoughVocalRoom() throws {
        var tail = try window(fade: 6)
        var intro = try window(words: [0..<2])
        // With no beat to drop on, the fade is placed by level
        tail.beats = nil
        tail.energy = Data(repeating: 200, count: 96) + Data((0..<24).map { UInt8(198 - 4 * $0) })
        intro.energy = Data(repeating: 196, count: 120)
        let voice = heardVoices(tail, intro)
        func mix(_ gain: Float = 1) -> Automix.Mix {
            Automix.plan(tail: tail, intro: intro, rate: rate, room: tail.frames, voices: voice, gainRatio: gain)
        }
        let prior = mix()
        tail.loudDB = -8
        #expect(mix().start == prior.start)
        intro.loudDB = -14
        let earlier = mix()
        #expect(earlier.start < prior.start && earlier.frames == prior.frames)
        #expect(mix(0.5).start > earlier.start)
        #expect(mix(.nan).start == prior.start && mix(0).start == prior.start)
        let late = Automix.Voices(last: rate, first: 0, pickup: true, quietTail: rate)
        #expect(plan(tail, intro, voices: late).start >= Int(29 * rate))
    }

    @Test func keepsThePeakOfAGradualFinalSwell() throws {
        var tail = try window(fade: 4)
        tail.energy = Data(repeating: 200, count: 106) + Data([196, 196, 190, 163, 170, 180, 182, 173, 158, 152, 143, 127, 111, 96])
        #expect(tail.quietEdge(below: -9, protectSwells: true) == 7 * tail.energyInterval)
    }

    @Test func trimsHalfASecondOfSilenceForAnImmediateButUnconfirmedOpening() throws {
        var tail = try window(fade: 1)
        tail.beats = nil
        tail.energy = Data(repeating: 200, count: 117) + Data([152, 100, 90])
        let intro = try window(words: [0..<0.2])
        let tight = Automix.Voices(last: rate, first: 0, quietTail: rate)
        let short = plan(tail, intro, voices: tight)
        #expect(short.start + short.frames == tail.frames - Int(rate / 2))
        tail.energy?[118] = 200
        let single = plan(tail, intro, voices: tight)
        #expect(single.start + single.frames == tail.frames)
    }

    @Test(arguments: [120.0, 124.0])
    func followsAPhraseOneBarEarlierInsideAnUnsungFade(bpm: Double) throws {
        var tail = try window(fade: 6, phrases: [12])
        let intro = try window(bpm: bpm)
        #expect(try choose(tail, intro).start == Int(14 * rate))
        tail.energy = Data(repeating: 200, count: 108) + Data(repeating: 140, count: 12)
        let mix = try choose(tail, intro)
        #expect(mix.start == Int(12 * rate))
        let played = mix.stretched?.decks.outgoing.songFrames(Double(mix.frames)) ?? Double(mix.frames)
        #expect(abs(played - 16 * rate) <= 1)
        #expect(try choose(tail, intro, room: 17).start == Int(14 * rate))
        #expect(try choose(window(phrases: [12]), intro).start == Int(14 * rate))
    }

    @Test func combinesAnEarlierEndingWithAShorterMarkedPhraseOnlyInAQuietRelease() throws {
        var tail = try window(fade: 4, phrases: [16])
        var intro = try window(phrases: [12])
        tail.energy = Data(repeating: 200, count: 112) + Data(repeating: 130, count: 8)
        intro.energy = Data(repeating: 200, count: 120)
        tail.loudDB = -10
        intro.loudDB = tail.loudDB
        let mix = try choose(tail, intro)
        #expect(mix.start == Int(16 * rate) && mix.frames == Int(12 * rate))
        tail.energy?[115] = 150
        #expect(try choose(tail, intro).start == Int(18 * rate))
    }

    @Test func extendsAShortRampToAMarkedPhrase() throws {
        var tail = try window(phrases: [20])
        var intro = try window(bpm: 133, phrases: [9])
        tail.energy = Data(repeating: 200, count: 120)
        intro.energy = tail.energy
        // 5 bars land on both phrase edges, 4 where no more fit
        #expect(try choose(tail, intro, room: 11).start == Int(20 * rate))
        #expect(try choose(tail, intro, room: 9).start == Int(22 * rate))
    }

    @Test func stepsBackBarsWhileOnlyAnUnsungFadeIsGivenUp() throws {
        // The first word leaves 4 bars, which would start 32 dB down a fade from 14 s, so 5 bars earlier, only 8 dB down by
        // their middle
        var tail = try window(fade: 16)
        let fading = Data(repeating: 200, count: 56) + Data((1...64).map { UInt8(200 - 2 * $0) })
        tail.energy = fading
        var intro = try window(words: [5..<8])
        intro.energy = Data(repeating: 200, count: 120)
        let mix = try choose(tail, intro)
        #expect(mix.start == Int(12 * rate) && mix.frames == Int(8 * rate))
        // Room for 2 bars alone, which step back too though they never cover the build
        var (late, slow) = (try window(fade: 4), try window(build: 6))
        (late.energy, slow.energy) = (Data(repeating: 200, count: 106) + Data(repeating: 120, count: 14), intro.energy)
        let short = try choose(late, slow, room: 7)
        #expect(short.start == Int(24 * rate) && short.frames == Int(4 * rate))
        // Never past a word still to come
        tail = try window(fade: 16, words: [26..<27])
        tail.energy = fading
        let sung = try choose(tail, intro)
        #expect(sung.start + sung.frames >= Int(27 * rate))
        // Nor into soft music that holds to the end, which no fade-out was measured over
        tail = try window()
        tail.energy = Data(repeating: 200, count: 56) + Data(repeating: 160, count: 64)
        let held = try choose(tail, intro)
        #expect(held.start + held.frames == tail.frames)
        // Nor a fade that may still be sung, its singing never heard
        tail = try window(fade: 16)
        (tail.cues, tail.voice, tail.energy) = (nil, nil, fading)
        let unknown = try choose(tail, intro)
        #expect(unknown.start + unknown.frames == tail.frames)
    }

    @Test func givesUpNoMoreOfAFadeWhereEarlierLandingsTieAtAnySampleRate() throws {
        // Keys apart leave 4 bars, 40 dB down a fade by their middle unless they land 4 bars back, and further back only ties
        var tail = try window(bpm: 121.3, bar: 0.37, fade: 13.5)
        tail.energy = Data(repeating: 200, count: 66) + Data(repeating: 120, count: 54)
        var intro = try window(bpm: 133)
        intro.energy = Data(repeating: 200, count: 20) + Data((1...16).map { UInt8(200 - 5 * $0) }) + Data(repeating: 120, count: 84)
        let top = 0.37 + 24 * 60 / 121.3
        let mix = try choose(tail, intro, heard: .apart)
        #expect(sizes(mix.layout) == [0, 3, 1] && abs(Double(mix.start) / rate - top) < 0.001)
        // The same seconds at 44.1 kHz, where every landing rounds another way
        let slow = 44_100.0
        let scaled = try #require(blend(tail.scaled(by: slow / rate), intro.scaled(by: slow / rate), heard: .apart, rate: slow))
        #expect(abs(Double(scaled.start) / slow - top) < 0.001 && abs(Double(scaled.frames) / slow - Double(mix.frames) / rate) < 0.001)
    }

    @Test func sticksWithTheBarWhereAPhraseOnTheBeatOnlyTiesAtAnySampleRate() throws {
        // 10 beats back a beat lands on a phrase, worth as much as giving up the fade costs, so no cleaner than the bar
        var tail = try window(bpm: 63, bar: 0.2, fade: 16, phrases: [2, 17.24])
        tail.energy = Data(repeating: 200, count: 56) + Data(repeating: 181, count: 64)
        var intro = try window(bpm: 68.04, bar: 0.1, words: [4..<12], phrases: [2, 16.11])
        intro.energy = Data(repeating: 200, count: 120)
        let onBar = 0.2 + 12 * 60 / 63 - 0.1 * 68.04 / 63
        for other in [rate, 44_100] {
            let mix = try #require(blend(tail.scaled(by: other / rate), intro.scaled(by: other / rate), rate: other))
            #expect(mix.landing == .phrase && abs(Double(mix.start) / other - onBar) < 0.001, "\(other)")
        }
    }

    @Test func leavesTheLastWordIntactEvenWhenThePhraseIsEarlier() throws {
        var tail = try window(fade: 6, words: [28..<29], phrases: [12])
        tail.energy = Data(repeating: 200, count: 108) + Data(repeating: 140, count: 12)
        let mix = try choose(tail, window())
        #expect(mix.start + mix.frames == tail.frames)
    }

    @Test func startsOnTheDownbeatWhenOnlyFourBarsFit() throws {
        let tail = try window()
        // 13 or 26 BPM apart ramps straight in over 3 bars
        for bpm in [133.0, 146] {
            let chosen = try choose(tail, window(bpm: bpm), room: 9)
            let clock = try #require(chosen.stretched?.clock)
            #expect(chosen.landing == .phrase)
            #expect(clock.rampFrom == 0 && clock.rampTo == 12 && clock.end == 16)
            #expect(clock.period(at: clock.frames) == clock.inPeriod)
        }
        // Past 30 BPM only 8 bars hold the ramp, and they don't fit
        #expect(try blend(tail, window(bpm: 151), room: 9) == nil)
    }

    @Test func extendsAcrossADeepDipOnlyWithTwoClearVocalEdges() throws {
        var tail = try window(fade: 6)
        var intro = try window()
        tail.beats = nil
        intro.beats = nil
        tail.energy = Data(repeating: 200, count: 104) + Data(repeating: 120, count: 16)
        intro.energy = Data(repeating: 120, count: 16) + Data(repeating: 200, count: 104)
        let clear = Automix.Voices(last: 3 * rate, first: 10 * rate, quietTail: 3 * rate)
        let mix = plan(tail, intro, voices: clear)
        #expect(mix.frames == Int(9 * rate))
        #expect(mix.start + mix.frames == tail.frames)
        // Otherwise no further than a blend aims for anyway
        let aim = Int(Automix.blendSeconds * rate)
        #expect(plan(tail, intro, voices: Automix.Voices(last: 3 * rate, quietTail: 3 * rate)).frames == aim)
        let tight = Automix.Voices(last: 2 * rate, first: 10 * rate, quietTail: 2 * rate)
        #expect(plan(tail, intro, voices: tight).frames == Int(6 * rate))
        #expect(Automix.plan(tail: tail, intro: intro, rate: rate, room: Int(6 * rate), voices: clear).frames == Int(6 * rate))
    }

    @Test func skipsOnlyTheUninterruptedQuietPartOfAFadeBeforeAnImmediateVocal() throws {
        var tail = try window(fade: 2)
        var intro = try window(words: [0..<3])
        tail.beats = nil
        intro.beats = nil
        let voice = Automix.Voices(last: 2.5 * rate, first: 0, quietTail: 2.5 * rate)
        tail.energy = Data(repeating: 200, count: 112) + Data(repeating: 100, count: 8)
        let mix = plan(tail, intro, voices: voice)
        #expect(mix.start + mix.frames == Int(28 * rate))
        tail.energy?[117] = 200
        let accent = plan(tail, intro, voices: voice)
        #expect(accent.start + accent.frames == tail.frames)
    }

    @Test(arguments: [0.0, 0.1])
    func opensOnTheFirstWordEvenWithSpaceForABeatmatchedPhrase(first: Double) throws {
        let intro = try window(words: [first..<2])
        var tail = try window(fade: 8)
        tail.energy = Data(repeating: 200, count: 80) + Data(repeating: 130, count: 40)
        let voices = heardVoices(tail, intro)
        func choose(room: Double = 30) -> Automix.Mix {
            Automix.plan(tail: tail, intro: intro, rate: rate, room: Int(room * rate), voices: voices)
        }
        // Dropped whole on the downbeat where the fade is under way, the rest of it washed rather than skipped
        let drop = choose()
        if case .drop(at: 0, rise: 0) = drop.style {} else { Issue.record("The opening must land whole, \(drop)") }
        #expect(drop.start == Int(22 * rate) && drop.start + drop.frames == tail.frames)
        #expect(choose(room: 4).start == Int(26 * rate))
        // With no beat to land on, the short fade where the outgoing has gone quiet
        tail.beats = nil
        let mix = choose()
        #expect(mix.frames == Int(0.3 * rate))
        #expect(mix.start + mix.frames == Int(20 * rate))
        if case .fade(.equalPower) = mix.style {} else { Issue.record("The opening must be unfiltered") }
        tail.energy?[118] = 200
        let accent = choose()
        #expect(accent.start + accent.frames == tail.frames)
        #expect(accent.frames == mix.frames)
    }

    @Test func coversAShortDecayBeforeAVocalButKeepsASingleQuietCell() throws {
        let intro = try window(words: [0..<2])
        var tail = try window(fade: 1)
        tail.beats = nil
        let voices = heardVoices(tail, intro)
        tail.energy = Data(repeating: 200, count: 117) + Data([136, 120, 104])
        let mix = plan(tail, intro, voices: voices)
        #expect(mix.start + mix.frames == tail.frames - Int(0.75 * rate))
        tail.energy?[118] = 200
        let accent = plan(tail, intro, voices: voices)
        #expect(accent.start + accent.frames == tail.frames)
    }

    @Test func preservesTheLastLineAndIgnoresIsolatedOrProvisionalPickups() throws {
        var tail = try window(fade: 6, words: [24..<28])
        tail.energy = Data(repeating: 200, count: 96) + Data(repeating: 130, count: 24)
        let intro = try window(words: [0..<2])
        let voices = heardVoices(tail, intro)
        // Dropped whole on the downbeat the last line ends on, the rest of the fade washed under it
        let drop = plan(tail, intro, voices: voices)
        if case .drop(at: 0, rise: 0) = drop.style {} else { Issue.record("The opening must land whole, \(drop)") }
        #expect(drop.start == Int(28 * rate) && drop.start + drop.frames == tail.frames)
        // With no beat to land on, the short fade from there
        tail.beats = nil
        let mix = plan(tail, intro, voices: voices)
        #expect(mix.start == Int(28 * rate))
        #expect(mix.frames == Int(3 * rate / MusicCues.ticks))

        let instrumental = try window()
        var provisional = intro
        provisional.cues?.detail = .provisional
        for uncertain in [provisional, try window(words: [0..<0.3])] {
            let partial = heardVoices(instrumental, uncertain)
            #expect(plan(instrumental, uncertain, voices: partial).frames >= Int(rate))
        }
    }

    @Test func protectsOpeningLyricsAndPartialScansWithoutTrimmingAnUnknownEnding() throws {
        var tail = try window(fade: 8)
        tail.cues = nil
        tail.voice = nil
        tail.energy = Data(repeating: 200, count: 92) + Data(repeating: 80, count: 28)
        var intro = try window(words: [0..<3])
        for lyrics in [Sung(), Sung(next: [1..<4])] {
            let voices = Automix.Voices(lyrics, tail: tail, intro: intro, tailEnd: 30, introStart: 1, rate: rate)
            let mix = plan(tail, intro, voices: voices)
            #expect(mix.frames == Int(0.3 * rate) && mix.start + mix.frames == tail.frames)
            intro.cues = nil
            intro.voice = nil
        }
    }

    @Test func keepsHeldQuietMusicBeforeABriefFade() throws {
        var tail = try window(fade: 1)
        tail.energy = Data(repeating: 200, count: 80) + Data(repeating: 130, count: 40)
        let intro = try window(words: [0..<2])
        let voices = heardVoices(tail, intro)
        let mix = plan(tail, intro, voices: voices)
        #expect(tail.frames - mix.start - mix.frames <= Int(1.5 * rate))
    }

    @Test(arguments: [119.7, 120.3, 120.375])
    func centresSmallTempoDifferencesWithoutStretching(bpm: Double) throws {
        let tail = try window()
        let intro = try window(bpm: bpm)
        let mix = try choose(tail, intro)
        let beats = Double(mix.layout.lead + mix.layout.ramp + mix.layout.settle) * 4
        let midpoint = Double(mix.start) + beats / 2 * 60 * rate / bpm
        let aligned = Double(tail.frames) - beats / 2 * 60 * rate / 120
        #expect(mix.stretched == nil && abs(midpoint - aligned) <= 0.5)
    }

    @Test func preservesAFinalAccentByLandingOnALaterBeat() throws {
        var tail = try window(fade: 1)
        tail.beats = Automix.Beats(period: 0.5 * rate, first: 0, downbeat: 0.5 * rate)
        tail.energy = Data(repeating: 200, count: 118) + Data(repeating: 90, count: 2)
        let found = try choose(tail, window())
        #expect(found.landing == .beat && found.start + found.frames == tail.frames)
    }

    @Test func meetsTheBeatAheadOfADeepFadeWhenTheLastAlignedEntryIsTooLate() throws {
        var tail = try window(fade: 12)
        tail.energy = Data(repeating: 200, count: 76) + Data(repeating: 130, count: 44)
        var intro = try window(bpm: 127)
        intro.energy = Data(repeating: 200, count: 120)
        let voices = heardVoices(tail, intro)
        let mix = Automix.plan(tail: tail, intro: intro, rate: rate, room: Int(12 * rate), voices: voices)
        // Two bars back the blend opens on the last loud second, and only the unsung fade is given up
        #expect(mix.decks != nil && mix.start == Int(18 * rate))
        let late = Automix.plan(tail: tail, intro: intro, rate: rate, room: Int(9 * rate), voices: voices)
        #expect(late.start >= tail.frames - Int(9 * rate))

        let verse = try window(bpm: 127, words: [1..<3])
        intro.cues = verse.cues
        intro.voice = verse.voice
        let lyrics = Automix.Voices(Sung(next: [8..<9]), tail: tail, intro: intro, tailEnd: 30, introStart: 0, rate: rate)
        let guarded = Automix.plan(tail: tail, intro: intro, rate: rate, room: Int(12 * rate), voices: lyrics)
        #expect(guarded.frames < Int(12 * rate))
    }

    @Test func refusesARampTooShortForTheVocoderToSettle() throws {
        let rate = 16_000.0
        let tail = try window(bpm: 595).scaled(by: rate / self.rate)
        let intro = try window(bpm: 600).scaled(by: rate / self.rate)
        let voices = Automix.Voices(last: 30 * rate, first: 30 * rate)
        let found = Automix.synced(tail: tail, intro: intro, rate: rate, room: tail.frames, voices: voices, heard: .detuned)
        #expect(found?.stretched == nil)
    }

    @Test func avoidsTwoQuietPassagesMeetingAndPreservesALoudEnding() throws {
        let second = Int(rate)
        let dip = (14 * second)..<(18 * second)
        let samples = stereo(30) { $0 < 3 * second || dip.contains($0) ? 0.005 : 0.5 }
        let envelope = try #require(analysed(samples).energy)
        var intro = try window()
        intro.energy = envelope
        var tail = intro
        #expect(try choose(tail, intro).start == 22 * second)
        tail = try window(fade: 6, phrases: [12])
        tail.energy = envelope
        #expect(try choose(tail, window()).start == 14 * second)
    }

    @Test func avoidsStartingAfterTheOutgoingSongHasFaded() throws {
        var tail = try window(fade: 10)
        var intro = try window()
        tail.energy = Data(repeating: 200, count: 80) + Data(repeating: 120, count: 40)
        intro.energy = Data(repeating: 200, count: 120)
        let late = Automix.energyCost(tail: tail, intro: intro, start: Int(22 * rate), frames: Int(8 * rate), decks: nil)
        let early = Automix.energyCost(tail: tail, intro: intro, start: Int(14 * rate), frames: Int(16 * rate), decks: nil)
        #expect(late > early + 1)
        // The fade starts at 20 s, so 8 bars 2 back, their middle still before it
        let mix = try choose(tail, intro)
        #expect(mix.start == Int(10 * rate) && mix.frames == Int(16 * rate))
        // Detuned keys clash less over the fade, so never earlier for them
        let detuned = try choose(tail, intro, heard: .detuned)
        #expect(detuned.start + detuned.frames == tail.frames)
    }

    @Test func dropsWhereAStretchedIncomingWouldPlayAlone() throws {
        // 40 dB down from 14 s on and holding, so there's no fade to give up and an 8 bar ramp would be heard on its own
        var tail = try window(bpm: 150)
        tail.energy = Data(repeating: 200, count: 56) + Data(repeating: 120, count: 64)
        var intro = try window(bpm: 121)
        intro.energy = Data(repeating: 200, count: 120)
        #expect(blend(tail, intro) == nil)
        if case .drop = plan(tail, intro, voices: heardVoices(tail, intro)).style {} else { Issue.record("dropped on the beat instead") }
        // Nor where the outgoing falls away only once the incoming is up
        tail.energy = Data(repeating: 200, count: 84) + Data(repeating: 120, count: 36)
        #expect(blend(tail, intro) == nil)
        // Within 5% of its own speed the ramp isn't heard as one
        var near = try window(bpm: 146)
        near.energy = intro.energy
        #expect(blend(tail, near) != nil)
        // And with the outgoing still there it's a mix
        tail.energy = intro.energy
        #expect(blend(tail, intro) != nil)
    }

    @Test func rescuesTheFirstWordWhenAFullPhraseWouldBuryIt() throws {
        let tail = try window()
        let early = try choose(tail, window(words: [2..<3]))
        let later = try choose(tail, window(words: [4..<5]))
        #expect(early.frames == Int(4 * rate))
        #expect(later.frames == Int(8 * rate))
    }
}
