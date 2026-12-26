import Foundation
import Testing
@testable import YTMAudio

struct AutomixHandoffTests {
    private func cues(_ bass: Range<Double> = 0..<30, drums: [Range<Double>] = [], phrases: [Double] = []) throws -> MusicCues {
        try #require(MusicCues(seconds: 30, vocals: [], bass: [bass], drums: drums, phrases: phrases))
    }

    private func trade(
        out: MusicCues? = nil, into: MusicCues? = nil, bars: Int = 8, multiple: Int = 1, ramp: ClosedRange<Int>? = nil
    ) -> Int {
        Automix.handoff(
            preferred: 4, bars: bars, multiple: multiple, ramp: ramp, outgoing: out, incoming: into,
            landing: 8, pickup: 0.25, outPeriod: 0.5, inPeriod: 0.625
        )
    }

    @Test func followsEachSongsOwnClock() throws {
        // Five bars after the landing is 18 s on the way out and 12.75 s on the way in.
        let out = try cues(0..<18)
        let into = try cues(12.75..<30)
        #expect(trade(out: out, into: into, ramp: 2...6) == 5)
        #expect(trade(out: out) == 5)
        #expect(trade(into: into) == 5)
        #expect(trade(out: out, into: into, multiple: 2) == 4)
    }

    @Test func keepsTheCentreUnlessTheCuesAgree() throws {
        let flat = try cues()
        let phrase = try cues(phrases: [7.75])
        let both = try cues(drums: [7.75..<30], phrases: [7.75])
        let bassStops = try cues(0..<7.75, drums: [7.75..<30], phrases: [7.75])
        #expect(trade() == 4)
        #expect(trade(out: flat, into: flat) == 4)
        #expect(trade(into: phrase) == 4)
        #expect(trade(into: both) == 3)
        #expect(trade(into: bassStops) == 2)
    }

    @Test func staysInsideTheBlendAndRampAndWithinTwoBars() throws {
        let sixth = try cues(15.25..<30)
        let seventh = try cues(17.75..<30)
        #expect(trade(into: sixth, multiple: 2, ramp: 2...6) == 6)
        #expect(trade(into: sixth, ramp: 3...5) == 4)
        #expect(trade(into: sixth, bars: 6) == 4)
        #expect(trade(into: seventh) == 4)
    }

    @Test func avoidsAPhraseChangeWhereTheresNoBassToTakeOver() throws {
        let out = try cues(0..<18, drums: [0..<18], phrases: [18])
        let into = try cues(0..<8.5)
        #expect(trade(out: out, into: into) == 3)
    }

    @Test func keepsTheLowEndWhenEitherDeckIsLocallyQuiet() throws {
        let data = Data(#"{"frames":480000,"bass":true,"outro":0,"build":0,"endsLoud":false}"#.utf8)
        let full = try JSONDecoder().decode(Automix.Analysis.self, from: data)
        var faded = full
        faded.energy = Data([200, 200, 200, 200, 140, 140, 140, 200, 200, 200])
        func trades(_ tail: Automix.Analysis, _ intro: Automix.Analysis) -> Bool {
            Automix.bassTrade((228_000, 12_000), tail: tail, intro: intro, start: 0, frames: 480_000, rate: 48_000, decks: nil) != nil
        }
        #expect(trades(full, full))
        #expect(!trades(faded, full))
        #expect(!trades(full, faded))
    }
}
