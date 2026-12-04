import Foundation
import Testing
@testable import YTMCore

/// A `next` answer, a deletion before the heat map, in milliseconds as YouTube sends
private func next(_ markers: [(start: Int, length: Int, value: Double)]) throws -> JSON {
    let list = markers.map { #"{"startMillis":"\#($0.start * 1000)","durationMillis":"\#($0.length * 1000)","intensityScoreNormalized":\#($0.value)}"# }
    return try json(#"""
    {"frameworkUpdates":{"entityBatchUpdate":{"mutations":[
      {"entityKey":"a","type":"ENTITY_MUTATION_TYPE_DELETE"},
      {"payload":{"macroMarkersListEntity":{"markersList":{"markerType":"MARKER_TYPE_HEATMAP","markers":[\#(list.joined(separator: ","))]}}}}
    ]}}}
    """#)
}

/// A `next` answer's player bar, each map's chapters as title and start in milliseconds
private func bar(_ maps: [(key: String, chapters: [(title: String, start: Int)])]) throws -> JSON {
    let entries = maps.map { map in
        let chapters = map.chapters.map { #"{"chapterRenderer":{"title":{"simpleText":"\#($0.title)"},"timeRangeStartMillis":\#($0.start)}}"# }
        return #"{"key":"\#(map.key)","value":{"chapters":[\#(chapters.joined(separator: ","))]}}"#
    }
    let path = #"{"playerOverlays":{"playerOverlayRenderer":{"decoratedPlayerBarRenderer":{"decoratedPlayerBarRenderer":{"playerBar":{"multiMarkersPlayerBarRenderer":{"markersMap":["#
    return try json(path + entries.joined(separator: ",") + "]}}}}}}}")
}

@Suite struct MarkersTests {
    @Test func takesTheUploadersChaptersOverYouTubes() throws {
        let markers = Markers(next: try bar([
            ("ANIMATION_ANNOTATION_MARKERS", []),
            ("AUTO_CHAPTERS", [("Opening", 0), ("Later", 5000)]),
            ("DESCRIPTION_CHAPTERS", [("Intro", 0), (" Guests ", 49000), (" ", 60000), ("Questions", 120500)]),
        ]))
        #expect(markers.replays == nil, "chapters come without a heat map")
        #expect(markers.chapters == [Chapter(title: "Intro", start: 0), Chapter(title: "Guests", start: 49), Chapter(title: "Questions", start: 120.5)])
        let auto = Markers(next: try bar([("AUTO_CHAPTERS", [("Opening", 0), ("Later", 5000)])]))
        #expect(auto.chapters.map(\.title) == ["Opening", "Later"])
    }

    @Test func brokenListsHaveNone() throws {
        #expect(Markers(next: try bar([("DESCRIPTION_CHAPTERS", [("Only", 0)])])).chapters.isEmpty)
        #expect(Markers(next: try bar([("DESCRIPTION_CHAPTERS", [("A", 0), ("B", 9000), ("C", 4000)])])).chapters.isEmpty)
        #expect(Markers(next: try bar([("DESCRIPTION_CHAPTERS", [("A", 0), ("B", 0)])])).chapters.isEmpty)
        let far = Markers(next: try bar([("DESCRIPTION_CHAPTERS", [("A", 0), ("B", 9000), ("C", Int.max), ("D", -1)])]))
        #expect(far.chapters.map(\.title) == ["A", "B"], "starts past an Int or before 0 are dropped")
        let curve = Markers(next: try next([(0, 100, 1), (100, 100, 0.5)]))
        #expect(curve.replays != nil && curve.chapters.isEmpty, "a heat map comes without chapters")
    }

    @Test func findsTheChapterPlaying() {
        let chapters = [Chapter(title: "A", start: 10), Chapter(title: "B", start: 49)]
        #expect(chapters.index(at: 5) == nil)
        #expect(chapters.index(at: 10) == 0)
        #expect(chapters.index(at: 48.9) == 0)
        #expect(chapters.index(at: 49) == 1)
        #expect(chapters.index(at: 3600) == 1)
    }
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
        #expect(ReplayCurve(next: try json("{}")) == nil)
        let empty = #"{"frameworkUpdates":{"entityBatchUpdate":{"mutations":[{},{"payload":{}}]}}}"#
        #expect(ReplayCurve(next: try json(empty)) == nil, "as YouTube answers them through the mask")
    }
}
