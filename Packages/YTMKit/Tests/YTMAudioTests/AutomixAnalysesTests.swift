import Foundation
import Testing
@testable import YTMAudio

struct AutomixAnalysesTests {
    /// Cached once so Codable, version and merge tests avoid re-synthesising and re-metering 32 s of audio each time
    private static let cachedBothWindows: AutomixAnalyses = {
        let tone = Automix.Tone(chroma: Automix.Tone.major, cents: 12)
        let tail = analysed(clicks(120, from: 0, for: 20), voice: .sung(first: 0, last: 48_000), tone: tone)
        var kept = AutomixAnalyses()
        kept.intro = analysed(clicks(120, from: 0.1, for: 12), voice: .unsung)
        kept.tail = .init(end: Int64(tail.frames), analysis: tail)
        return kept
    }()

    private func bothWindows() -> AutomixAnalyses {
        Self.cachedBothWindows
    }

    @Test func readsBackTheAnalysesKept() throws {
        let kept = bothWindows()
        let read = try JSONDecoder().decode(AutomixAnalyses.self, from: JSONEncoder().encode(kept))
        #expect(read.compatible == kept)
    }

    @Test func keepsCuesInSongTimeAcrossReplaysAndSampleRates() throws {
        var kept = bothWindows()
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

    private func versionSix() throws -> AutomixAnalyses {
        let data = Data(#"{"version":6,"modelled":["intro","tail"]}"#.utf8)
        var old = try JSONDecoder().decode(AutomixAnalyses.self, from: data)
        old.intro = bothWindows().intro
        old.intro?.beats?.source = .beatThis
        old.tail = bothWindows().tail
        return old
    }

    @Test func dropsOnlyLegacySingingWhenMigratingAndMerging() throws {
        var old = try versionSix()
        old.intro?.cues = MusicCues(seconds: 12, vocals: [], bass: [], drums: [], phrases: [], detail: .singing)
        let kept = try #require(old.compatible)
        #expect(kept.version == AutomixAnalyses.current)
        #expect(kept.predicted(.intro) && kept.predicted(.tail))
        #expect(kept.intro?.beats?.source == .beatThis && kept.tail?.analysis.beats == old.tail?.analysis.beats)
        #expect(kept.tail?.end == old.tail?.end && kept.tail?.analysis.tone == old.tail?.analysis.tone)
        #expect(kept.intro?.cues == nil && kept.intro?.voice == nil && kept.tail?.analysis.voice == nil)
        #expect(AutomixAnalyses().merged(with: old) == kept)

        var fresh = AutomixAnalyses()
        fresh.intro = bothWindows().intro
        let cues = try #require(MusicCues(seconds: 12, vocals: [1..<2], bass: [], drums: [], phrases: [], detail: .singing))
        fresh.intro?.cues = cues
        fresh.intro?.voice = cues.voice(rate: Fixtures.rate, frames: Int(12 * Fixtures.rate))
        for merged in [fresh.merged(with: old), old.merged(with: fresh)] {
            #expect(merged.intro?.cues == cues && merged.intro?.voice == fresh.intro?.voice)
            #expect(merged.intro?.beats == kept.intro?.beats && merged.tail == kept.tail)
            #expect(merged.predicted(.intro) && merged.predicted(.tail))
        }
    }

    @Test func keepsMusicUnderstandingVocalsFromVersionSix() throws {
        var old = try versionSix()
        old.intro?.cues = MusicCues(seconds: 12, vocals: [], bass: [], drums: [1..<3], phrases: [], detail: .instruments)
        let tail = try #require(old.tail)
        var analysis = tail.analysis
        analysis.cues = MusicCues(seconds: 20, vocals: [0..<1], bass: [], drums: [], phrases: [6])
        old.tail = .init(end: tail.end, analysis: analysis)
        let kept = try #require(old.compatible)
        #expect(kept.intro == old.intro && kept.tail == old.tail)
    }

    @Test func retriesOnlyUnconfirmedVersionEightRhythmOnce() throws {
        var old = try JSONDecoder().decode(AutomixAnalyses.self, from: Data(#"{"version":8}"#.utf8))
        var intro = try #require(bothWindows().intro)
        intro.cues = MusicCues(seconds: 12, vocals: [1..<2], bass: [], drums: [], phrases: [5])
        old.intro = intro
        let retry = try #require(old.compatible)
        #expect(retry.intro?.beats == intro.beats && retry.intro?.voice == intro.voice)
        #expect(retry.intro?.cues?.detail == .instruments)
        var scanned = AutomixAnalyses()
        scanned.intro = intro
        #expect(scanned.merged(with: old).compatible == scanned)
        old.intro?.beats?.source = .music
        #expect(old.compatible?.intro == old.intro)
        old.intro?.beats = .init(period: 24_000, first: 0, downbeat: 0, source: .beatThis)
        #expect(old.compatible?.intro == old.intro)
        old.intro?.beats = nil
        #expect(old.compatible?.intro?.cues?.detail == .instruments)
    }

    @Test func mergingTheSameGridKeepsItsBorrowedBar() {
        var partial = bothWindows()
        partial.intro?.beats = .init(period: 24_000, first: 0, downbeat: nil, source: .beatThis)
        var complete = partial
        complete.intro?.beats = .init(period: 24_000, first: 0, downbeat: 48_000, source: .beatThis)
        for merged in [partial.merged(with: complete), complete.merged(with: partial)] {
            #expect(merged.intro?.beats?.downbeat == 48_000)
        }
    }

    @Test func tracksSuccessfulPredictionsForEachWindow() {
        var analyses = bothWindows()
        #expect(!analyses.predicted(.intro) && !analyses.predicted(.tail))
        analyses.mark(.tail, modelled: true)
        #expect(!analyses.predicted(.intro) && analyses.predicted(.tail))
        analyses.mark(.tail, modelled: false)
        #expect(!analyses.predicted(.tail), "a failure asks again")
    }

    @Test func mergeKeepsBeatModelledWindowsOverUnmodelledSaves() {
        var older = bothWindows()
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
            var old = bothWindows()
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
        var light = bothWindows()
        light.intro?.cues = MusicCues(seconds: 12, vocals: [], bass: [], drums: [], phrases: [], detail: .instruments)
        light.intro?.beats?.source = .beatThis
        light.mark(.intro, modelled: true)
        let beat = try #require(light.intro?.beats)
        var full = bothWindows()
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

    @Test func keepsVersionSevenVocalsAvailableUntilRefinement() throws {
        var old = try JSONDecoder().decode(AutomixAnalyses.self, from: Data(#"{"version":7}"#.utf8))
        old.intro = bothWindows().intro
        let cues = try #require(MusicCues(singing: [true, true]))
        old.intro?.cues = cues
        old.intro?.voice = cues.voice(rate: 48_000, frames: 96_000)
        let migrated = try #require(old.compatible?.intro)
        #expect(migrated.cues?.detail == .provisional)
        #expect(migrated.voice == old.intro?.voice && migrated.beats == old.intro?.beats)
    }

    @Test func provisionalCuesSurviveDiskButNeverReplaceRefinedOnes() throws {
        var first = bothWindows()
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
        var known = bothWindows()
        let cues = try #require(MusicCues(seconds: 12, vocals: [1..<2], bass: [], drums: [], phrases: [], detail: .singing))
        known.intro?.cues = cues
        known.intro?.voice = cues.voice(rate: Fixtures.rate, frames: Int(12 * Fixtures.rate))
        var unknown = bothWindows()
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
