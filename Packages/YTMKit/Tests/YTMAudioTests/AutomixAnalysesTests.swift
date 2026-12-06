import Foundation
import Testing
@testable import YTMAudio

struct AutomixAnalysesTests {
    @Test func plansTheSameBlendFromAnalysesKept() throws {
        let tail = analysed(clicks(120, from: 0, for: 20))
        let intro = analysed(clicks(120, from: 0.1, for: 12))
        var kept = AutomixAnalyses()
        kept.intro = intro
        kept.tail = .init(end: Int64(tail.frames), analysis: tail)
        let read = try JSONDecoder().decode(AutomixAnalyses.self, from: JSONEncoder().encode(kept))
        #expect(read == kept && read.fresh != nil)
        let again = plan(try #require(read.tail).analysis, try #require(read.intro))
        #expect(again.frames == plan(tail, intro).frames)
    }

    @Test func leavesThoseAnOlderBuildMade() throws {
        let old = try JSONDecoder().decode(AutomixAnalyses.self, from: Data(#"{"version":0}"#.utf8))
        #expect(old.fresh == nil)
    }
}
