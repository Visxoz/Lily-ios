import Foundation
import Testing
@testable import YTMAudio

struct AutomixAnalysesTests {
    private func bothWindows() -> AutomixAnalyses {
        let tail = analysed(clicks(120, from: 0, for: 20))
        var kept = AutomixAnalyses()
        kept.intro = analysed(clicks(120, from: 0.1, for: 12))
        kept.tail = .init(end: Int64(tail.frames), analysis: tail)
        return kept
    }

    @Test func plansTheSameBlendFromAnalysesKept() throws {
        let kept = bothWindows()
        let read = try JSONDecoder().decode(AutomixAnalyses.self, from: JSONEncoder().encode(kept))
        #expect(read == kept && read.fresh(modelling: false) != nil)
        let tail = try #require(kept.tail).analysis
        let again = plan(try #require(read.tail).analysis, try #require(read.intro))
        #expect(again.frames == plan(tail, try #require(kept.intro)).frames)
    }

    @Test func leavesThoseAnOlderBuildMade() throws {
        let old = try JSONDecoder().decode(AutomixAnalyses.self, from: Data(#"{"version":0}"#.utf8))
        #expect(old.fresh(modelling: false) == nil)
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
}
