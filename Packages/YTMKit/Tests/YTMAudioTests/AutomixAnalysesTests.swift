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
        #expect(read == kept && read.fresh(modelling: false) != nil)
    }

    @Test func leavesThoseAnOlderBuildMade() throws {
        let old = try JSONDecoder().decode(AutomixAnalyses.self, from: Data(#"{"version":0}"#.utf8))
        #expect(old.fresh(modelling: false) == nil)
        // From before the voice and tone were kept
        let unheard = #"{"version":2,"intro":{"frames":480000,"bass":false,"outro":0,"build":0,"endsLoud":true}}"#
        let two = try JSONDecoder().decode(AutomixAnalyses.self, from: Data(unheard.utf8))
        #expect(two.intro?.voice == nil && two.fresh(modelling: false) == nil)
    }

    @Test func makesAfreshWhatTheBeatModelHasNotAnswered() throws {
        var analyses = bothWindows()
        // As kept before the model, with no record of it
        let made = try #require(analyses.fresh(modelling: true))
        #expect(made.intro == nil && made.tail == nil, "both made afresh once the model is installed")
        analyses.mark(.tail, modelled: true)
        let fresh = try #require(analyses.fresh(modelling: true))
        #expect(fresh.intro == nil && fresh.tail == analyses.tail, "the intro made without the model")
        #expect(analyses.fresh(modelling: false) == analyses, "all of them while there is no model")
        analyses.mark(.tail, modelled: false)
        #expect(analyses.fresh(modelling: true)?.tail == nil, "a failure asks again")
    }

    @Test func mergeKeepsBeatModelledWindowsOverUnmodelledSaves() {
        var older = bothWindows()
        older.mark(.intro, modelled: true)
        older.mark(.tail, modelled: true)
        var unmodelled = AutomixAnalyses()
        unmodelled.tail = .init(end: 99_999, analysis: analysed(clicks(100, from: 0, for: 10), voice: .unsung))
        let merged = unmodelled.merged(with: older)
        #expect(merged.tail == older.tail && merged.intro == older.intro)
        #expect(merged.fresh(modelling: true)?.tail == older.tail && merged.fresh(modelling: true)?.intro == older.intro)
    }
}
