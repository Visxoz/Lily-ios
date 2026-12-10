import Foundation
import Testing
@testable import YTMCore

@Suite struct SponsorBlockTests {
    /// A bucket as the API answers, another video sharing the hash's start
    private static let answer = """
        [
          {"videoID": "other", "segments": [{"segment": [1, 2], "category": "music_offtopic", "actionType": "skip"}]},
          {"videoID": "abc", "segments": [
            {"segment": [40, 50], "category": "music_offtopic", "actionType": "skip", "videoDuration": 200},
            {"segment": [0, 12.5], "category": "music_offtopic", "actionType": "skip", "videoDuration": 0},
            {"segment": [45, 60], "category": "sponsor", "actionType": "skip"},
            {"segment": [70, 80], "category": "music_offtopic", "actionType": "mute"},
            {"segment": [90, 95], "category": "filler", "actionType": "skip"},
            {"segment": [99, 99], "category": "intro", "actionType": "skip"},
            {"segment": [-1, 3], "category": "intro", "actionType": "skip"}
          ]}
        ]
        """

    @Test func readsThisVideosSkipsInOrder() throws {
        let found = try SponsorBlock.segments(in: Data(Self.answer.utf8), videoId: "abc")
        #expect(found == [
            SkipSegment(category: .musicOfftopic, start: 0, end: 12.5, length: nil),
            SkipSegment(category: .musicOfftopic, start: 40, end: 50, length: 200),
            SkipSegment(category: .sponsor, start: 45, end: 60, length: nil),
        ], "mutes, unknown kinds and empty or negative spans left out, overlaps kept apart")
        #expect(found.joined() == [
            SkipSegment(category: .musicOfftopic, start: 0, end: 12.5, length: nil),
            SkipSegment(category: .musicOfftopic, start: 40, end: 60, length: 200),
        ])
        #expect(try SponsorBlock.segments(in: Data(Self.answer.utf8), videoId: "missing").isEmpty)
    }

    @Test func sendsOnlyTheHashsStart() throws {
        let request = try #require(SponsorBlock.request(videoId: "dQw4w9WgXcQ", categories: [.sponsor, .musicOfftopic]))
        let url = try #require(request.url)
        #expect(SponsorBlock.prefixLength == 5)
        #expect(url.host() == SponsorBlock.host)
        #expect(!url.absoluteString.contains("dQw4w9WgXcQ"))
        #expect(url.lastPathComponent.count == 5)
        #expect(url.query() == "category=music_offtopic&category=sponsor&actionType=skip")
        #expect(!request.allowsConstrainedNetworkAccess)
        #expect(request.assumesHTTP3Capable)
        #expect(HTTP.isAllowed(url))
    }
}
