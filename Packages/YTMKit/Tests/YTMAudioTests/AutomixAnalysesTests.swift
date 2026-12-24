import Foundation
import Testing
@testable import YTMAudio

struct AutomixAnalysesTests {
    /// Cached once so Codable, version and merge tests avoid re-synthesising and re-metering 32 s of audio each time
    private static let bothWindows: AutomixAnalyses = {
        let tone = Automix.Tone(chroma: Automix.Tone.major, cents: 12)
        let tail = analysed(clicks(120, from: 0, for: 20), voice: .sung(first: 0, last: 48_000), tone: tone)
        var kept = AutomixAnalyses()
        kept.intro = analysed(clicks(120, from: 0.1, for: 12), voice: .unsung)
        kept.tail = .init(end: Int64(tail.frames), analysis: tail)
        return kept
    }()

    @Test func readsBackTheAnalysesKept() throws {
        let kept = Self.bothWindows
        let read = try JSONDecoder().decode(AutomixAnalyses.self, from: JSONEncoder().encode(kept))
        #expect(read.compatible == kept)
    }

    @Test func keepsCuesInSongTimeAcrossReplaysAndSampleRates() throws {
        var kept = Self.bothWindows
        let cues = try #require(MusicCues(seconds: 12, vocals: [-1..<1, 3..<4, 11..<14], bass: [], drums: [], phrases: [6]))
        kept.intro?.cues = cues
        let saved = try JSONEncoder().encode(kept)
        let read = try JSONDecoder().decode(AutomixAnalyses.self, from: saved)
        let intro = try #require(read.intro?.scaled(by: 44_100 / 48_000))
        #expect(intro.cues == cues)
        #expect(cues.vocals(rate: 44_100, frames: intro.frames) == [0..<44_100, 132_300..<176_400, 485_100..<529_200])
        #expect(cues.phrase(near: 6, tolerance: 0.1))
        #expect(!cues.phrase(near: 6.3, tolerance: 0.1))
        #expect(!cues.drums(at: .nan))
        let edge = try #require(MusicCues(seconds: 1, vocals: [], bass: [], drums: [], phrases: [0.7]))
        #expect(edge.phrase(near: 0.8, tolerance: 0.1))
        for invalid in [Data(), Data([255, 0]), Data([1, 16]), Data(repeating: 0, count: 342)] {
            let encoded = try JSONEncoder().encode(invalid)
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(MusicCues.self, from: encoded) }
        }
    }

    @Test func rejectsUnsupportedVersions() throws {
        let old = try JSONDecoder().decode(AutomixAnalyses.self, from: Data(#"{"version":0}"#.utf8))
        #expect(old.compatible == nil)
        // From before the voice and tone were kept
        let unheard = #"{"version":2,"intro":{"frames":480000,"bass":false,"outro":0,"build":0,"endsLoud":true}}"#
        let two = try JSONDecoder().decode(AutomixAnalyses.self, from: Data(unheard.utf8))
        #expect(two.intro?.voice == nil && two.compatible == nil)
        let future = try JSONDecoder().decode(AutomixAnalyses.self, from: Data(#"{"version":99}"#.utf8))
        #expect(future.compatible == nil)
    }

    @Test func mergingTheSameGridKeepsItsBorrowedBar() {
        var partial = Self.bothWindows
        partial.intro?.beats = .init(period: 24_000, first: 0, downbeat: nil, source: .beatThis)
        var complete = partial
        complete.intro?.beats = .init(period: 24_000, first: 0, downbeat: 48_000, source: .beatThis)
        for merged in [partial.merged(with: complete), complete.merged(with: partial)] {
            #expect(merged.intro?.beats?.downbeat == 48_000)
        }
    }

    @Test func tracksSuccessfulPredictionsForEachWindow() {
        var analyses = Self.bothWindows
        #expect(!analyses.predicted(.intro) && !analyses.predicted(.tail))
        analyses.mark(.tail, modelled: true)
        #expect(!analyses.predicted(.intro) && analyses.predicted(.tail))
        analyses.mark(.tail, modelled: false)
        #expect(!analyses.predicted(.tail), "a failure asks again")
    }

    @Test func mergeKeepsBeatModelledWindowsOverUnmodelledSaves() {
        var older = Self.bothWindows
        older.mark(.intro, modelled: true)
        older.mark(.tail, modelled: true)
        var unmodelled = AutomixAnalyses()
        unmodelled.tail = .init(end: 99_999, analysis: analysed(clicks(100, from: 0, for: 10), voice: .unsung))
        let merged = unmodelled.merged(with: older)
        #expect(merged.tail == older.tail && merged.intro == older.intro)
        #expect(merged.predicted(.tail) && merged.predicted(.intro))
    }

    @Test func anImpossibleCachedEndDoesNotDiscardTheIntroOrSuppressAnotherScan() throws {
        for end: Int64 in [0, 1] {
            var old = Self.bothWindows
            old.mark(.intro, modelled: true)
            old.mark(.tail, modelled: true)
            old.tail = .init(end: end, analysis: try #require(old.tail?.analysis))
            let saved = try JSONDecoder().decode(AutomixAnalyses.self, from: JSONEncoder().encode(old))
            for result in [try #require(saved.compatible), AutomixAnalyses().merged(with: saved)] {
                #expect(result.tail == nil && !result.predicted(.tail))
                #expect(result.intro == old.intro && result.predicted(.intro))
            }
        }
    }

    @Test func keepsTheBetterBeatGridAndPhrasesInEitherOrder() throws {
        var light = Self.bothWindows
        light.intro?.cues = MusicCues(seconds: 12, vocals: [], bass: [], drums: [], phrases: [], detail: .instruments)
        light.intro?.beats?.source = .beatThis
        light.mark(.intro, modelled: true)
        let beat = try #require(light.intro?.beats)
        var full = Self.bothWindows
        full.intro?.beats?.source = .music
        full.intro?.cues = MusicCues(seconds: 12, vocals: [], bass: [], drums: [], phrases: [5])
        for merged in [light.merged(with: full), full.merged(with: light)] {
            #expect(merged.predicted(.intro))
            let result = try #require(merged.intro)
            #expect(result.beats == beat)
            #expect(result.cues == full.intro?.cues)
        }
        light.intro?.beats?.source = .onsets
        let fallback = full.merged(with: light)
        #expect(fallback.predicted(.intro) && fallback.intro?.beats?.source == .music)
    }

    @Test func provisionalCuesSurviveDiskButNeverReplaceRefinedOnes() throws {
        var first = Self.bothWindows
        first.intro?.cues = MusicCues(singing: [true, false], provisional: true)
        let disk = try JSONDecoder().decode(AutomixAnalyses.self, from: JSONEncoder().encode(first))
        #expect(disk.intro?.cues?.detail == .provisional)
        var refined = first
        refined.intro?.cues = MusicCues(singing: [false, false])
        for merged in [disk.merged(with: refined), refined.merged(with: disk)] {
            #expect(merged.intro?.cues == refined.intro?.cues)
        }
    }

    @Test func missingCuesNeverReplaceKnownSinging() throws {
        var known = Self.bothWindows
        let cues = try #require(MusicCues(seconds: 12, vocals: [1..<2], bass: [], drums: [], phrases: [], detail: .singing))
        known.intro?.cues = cues
        known.intro?.voice = cues.voice(rate: Fixtures.rate, frames: Int(12 * Fixtures.rate))
        var unknown = Self.bothWindows
        unknown.intro?.voice = nil
        for saved in [unknown.merged(with: known), known.merged(with: unknown)] {
            #expect(saved.intro?.voice == known.intro?.voice)
            #expect(saved.intro?.cues == cues)
        }
    }

    @Test func keepsDecimalLyricEdgesOnTheirTick() throws {
        let cues = try #require(MusicCues(seconds: 30, vocals: [], bass: [], drums: [], phrases: []))
        let withWords = cues.vocals(rate: 10, frames: 300, lyrics: [88.1..<88.2], origin: 70)
        #expect(withWords == [181..<182])
        #expect(cues.vocals(rate: 10, frames: 300).isEmpty)
    }
}
