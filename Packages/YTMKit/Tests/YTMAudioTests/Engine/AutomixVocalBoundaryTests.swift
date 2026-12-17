import Foundation
import Testing
@testable import YTMAudio

struct AutomixVocalBoundaryTests {
    private func passage(_ ranges: [Range<Double>], detail: MusicCues.Detail = .phrases, floor: Float = 0.001) -> Automix.Analysis {
        var window = analysed(noise(8) { (2..<6).contains($0) ? 1 : floor })
        window.cues = MusicCues(seconds: 8, vocals: ranges, bass: [], drums: [], phrases: [], detail: detail, confidentOpening: true)
        window.voice = window.cues?.voice(rate: Fixtures.rate, frames: window.frames)
        return window
    }

    private func voices(_ window: Automix.Analysis, lyrics: Sung = Sung()) -> Automix.Voices {
        Automix.Voices(lyrics, tail: window, intro: window, tailEnd: 8, introStart: 0, rate: Fixtures.rate)
    }

    @Test func boundsAnInstrumentRangeThatContinuesIntoSilence() throws {
        let window = passage([0..<8])
        let found = voices(window)
        let singing = try #require(found.singing)
        let after = try #require(found.quietTail)
        let before = try #require(found.first)
        #expect((1...1.9).contains(seconds(after)) && (1...1.9).contains(seconds(before)))
        #expect(found.last == after && singing.into.first?.lowerBound == before)
        #expect(!found.pickup)
        #expect(!singing.clash(start: Double(window.frames) - after - before, frames: after + before, decks: nil))
        #expect(window.cues?.vocals(rate: 1, frames: 8) == [0..<8])
    }

    @Test func correctsAnOpeningInSilenceBeforeTheTailScanArrives() {
        let intro = passage([0..<8])
        var tail = intro
        tail.cues = nil
        tail.voice = nil
        let partial = Automix.Voices(Sung(), tail: tail, intro: intro, tailEnd: 8, introStart: 0, rate: Fixtures.rate)
        #expect(!partial.pickup && partial.first == voices(intro).first)
        #expect(partial.quietTail == nil && partial.singing == nil)
    }

    @Test func keepsQuietWordsAndIndependentEvidence() {
        let lyrics = Sung(current: [7..<8], next: [0..<1])
        for found in [
            voices(passage([0..<8]), lyrics: lyrics),
            voices(passage([0..<8], detail: .singing)),
            voices(passage([0..<8], floor: 0.02)),
            voices(passage([0..<1, 7..<8])),
        ] {
            #expect(found.quietTail == 0 && found.first == 0)
            #expect(found.pickup)
        }
    }

    @Test(arguments: [false, true])
    func keepsWeakAppleRangesForCollisionChecksOnly(confident: Bool) throws {
        let cues = try #require(MusicCues(
            seconds: 8, vocals: [0..<8], bass: [], drums: [], phrases: [], confidentOpening: confident
        ))
        let saved = try JSONDecoder().decode(MusicCues.self, from: JSONEncoder().encode(cues))
        #expect(saved.opensWithSinging == confident)
        #expect(saved.vocals(rate: 1, frames: 8) == [0..<8])
        var intro = passage([0..<8], floor: 0.02)
        intro.cues = saved
        #expect(voices(intro).pickup == confident)
        #expect(voices(intro, lyrics: Sung(next: [0..<1])).pickup)
    }
}
