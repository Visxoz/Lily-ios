import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

struct SessionSnapshotTests {
    @Test func keepsShortQueuesWholeAndLongOnesAroundTheTrack() {
        #expect(SessionSnapshot.window(count: 400, index: 350) == 0..<400)
        #expect(SessionSnapshot.window(count: 1000, index: 100) == 0..<500)
        #expect(SessionSnapshot.window(count: 1000, index: 600) == 350..<850)
        #expect(SessionSnapshot.window(count: 1000, index: 990) == 740..<1000)
    }

    @Test func savesTheWindowWithItsRecommendations() throws {
        var queue = Queue<Track>(seed: 1)
        queue.set(items: (0..<1000).map { song("\($0)") }, start: 600, shuffle: false)
        queue.insertRecommended(song("r1"), at: 601)
        queue.insertRecommended(song("r2"), at: 900)
        let snapshot = try #require(SessionSnapshot(queue, position: 12, duration: 200))
        #expect(snapshot.queue.count == 500)
        #expect(snapshot.queue[snapshot.index].id == "600")
        #expect(snapshot.recommended == [251], "r2 falls outside the window")
        #expect(SessionSnapshot(Queue<Track>(), position: 0, duration: 0) == nil, "nothing to save")
    }

    @Test func savesTheSongsTheUserQueuedAndReadsOlderSessions() throws {
        var queue = Queue<Track>(seed: 1)
        queue.set(items: [song("a"), song("b")], start: 0, shuffle: false)
        queue.enqueue([song("q")], next: false)
        var snapshot = try #require(SessionSnapshot(queue, position: 0, duration: 0))
        #expect(snapshot.queued == [1])
        snapshot.queued = nil
        let older = try JSONDecoder().decode(SessionSnapshot.self, from: JSONEncoder().encode(snapshot))
        #expect(older.queued == nil && older.queue.count == 3)
    }

    @Test @MainActor func filesThatOutliveARatingLeaveItOut() throws {
        var liked = song("a")
        liked.rating = .like
        var queue = Queue<Track>(seed: 1)
        queue.set(items: [liked], start: 0, shuffle: false)
        let snapshot = try #require(SessionSnapshot(queue, position: 0, duration: 0))
        #expect(snapshot.queue == songs("a"))

        var history = PlayHistory()
        history.record(liked)
        #expect(history.tracks == songs("a"))

        var searches = RecentSearches()
        let (first, again) = (searches.recordPlay(liked), searches.recordPlay(liked))
        #expect(first && !again, "the same song, so nothing to save")
        #expect(searches.played == songs("a"))

        var picks = VersionPicks()
        picks.pick(liked, for: song("b"))
        #expect(picks.version(of: "b") == song("a"))

        let downloads = Rig().player.downloads
        downloads.download(liked)
        #expect(downloads.index.singles == songs("a"))
        #expect(Card(song: liked).track == song("a"))
    }
}
