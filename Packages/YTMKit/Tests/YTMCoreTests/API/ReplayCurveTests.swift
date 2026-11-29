import Foundation
import Testing
@testable import YTMCore

/// A `next` answer as the field mask leaves it, a deletion then the heat map of `markers`, whose seconds are
/// sent in milliseconds as YouTube does
private func next(_ markers: [(start: Int, length: Int, value: Double)]) throws -> JSON {
    let list = markers.map { #"{"startMillis":"\#($0.start * 1000)","durationMillis":"\#($0.length * 1000)","intensityScoreNormalized":\#($0.value)}"# }
    return try JSON(data: Data(#"""
    {"frameworkUpdates":{"entityBatchUpdate":{"mutations":[
      {"entityKey":"a","type":"ENTITY_MUTATION_TYPE_DELETE"},
      {"payload":{"macroMarkersListEntity":{"markersList":{"markerType":"MARKER_TYPE_HEATMAP","markers":[\#(list.joined(separator: ","))]}}}}
    ]}}}
    """#.utf8))
}

@Suite struct ReplayCurveTests {
    @Test func resamplesAndFindsTheBestPartAfterTheIntro() throws {
        let curve = try #require(ReplayCurve(next: try next([(0, 40, 1), (40, 40, 0.3), (80, 40, 0.9), (120, 40, 0.5), (160, 40, 0.2)])))
        #expect(curve.intensities.count == ReplayCurve.count)
        #expect(curve.intensities[0] == 1)
        #expect(curve.intensities[20] == 0.3, "the bin from 40 s to 42 s")
        #expect(curve.intensities[99] == 0.2)
        #expect(curve.peak == 80, "the intro, though higher, is passed over")
    }

    @Test func aCurveThatOnlyFallsHasNoBestPart() throws {
        let falling = try #require(ReplayCurve(next: try next([(0, 100, 1), (100, 100, 0.5)])))
        #expect(falling.peak == nil)
        let introRise = try #require(ReplayCurve(next: try next([(0, 5, 0.2), (5, 5, 1), (10, 190, 0.1)])))
        #expect(introRise.peak == nil, "a rise within the first 10 s is still the intro")
        let uptick = try #require(ReplayCurve(next: try next([(0, 10, 1), (10, 10, 0.4), (20, 10, 0.45), (30, 170, 0.3)])))
        #expect(uptick.peak == nil, "too small a rise to stand out")
    }

    @Test func songsWithFewPlaysHaveNone() throws {
        #expect(ReplayCurve(next: try JSON(data: Data("{}".utf8))) == nil)
        let empty = #"{"frameworkUpdates":{"entityBatchUpdate":{"mutations":[{},{"payload":{}}]}}}"#
        #expect(ReplayCurve(next: try JSON(data: Data(empty.utf8))) == nil, "as YouTube answers them through the mask")
    }
}
