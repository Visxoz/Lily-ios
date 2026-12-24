import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

struct SmartShuffleTests {
    private func queue(_ count: Int) -> Queue<Track> {
        var queue = Queue<Track>(seed: 7)
        queue.set(items: (0..<count).map { song("\($0)") }, start: 0, shuffle: false)
        return queue
    }

    @Test func asksForABatchWhenThePoolIsDry() {
        var smart = SmartShuffle()
        var queue = queue(20)
        let seed = smart.topUp(&queue, recent: [], blocked: Blocked())
        #expect(seed != nil)
        #expect(smart.fetching)
        let result14 = smart.topUp(&queue, recent: [], blocked: Blocked())
        #expect(result14 == nil, "one batch at a time")
        #expect(queue.recommendedIndices.isEmpty)
    }

    @Test func placesOneRecommendationAfterEveryThreeOrFourOwnSongsAhead() {
        var smart = SmartShuffle()
        var queue = queue(20)
        _ = smart.topUp(&queue, recent: ["r0"], blocked: Blocked())
        let fresh = smart.receive((0..<10).map { song("r\($0)") } + [song("5")], generation: smart.generation, blocked: Blocked())
        #expect(fresh)
        // Blocked after the batch arrived.
        _ = smart.topUp(&queue, recent: ["r0"], blocked: Blocked(artists: [ArtistRef(id: "UCr1", name: "Artist r1")]))
        let marks = queue.recommendedIndices
        #expect(marks.count >= 2)
        var own = 0
        var runs: [Int] = []
        for index in 0..<queue.count {
            if queue.entries[index].isRecommended {
                runs.append(own)
                own = 0
            } else {
                own += 1
            }
        }
        #expect(runs.allSatisfy { (3...4).contains($0) }, "the playing song counts towards the first run")
        #expect(!queue.items.contains { $0.id == "r0" }, "recently played songs are not recommended")
        #expect(queue.items.filter { $0.id == "5" }.count == 1, "nor songs already in the queue")
        #expect(!queue.items.contains { $0.id == "r1" }, "nor a blocked artist's")
        let lastOwn = queue.items.lastIndex { !$0.id.hasPrefix("r") } ?? 0
        #expect(marks.allSatisfy { $0 < lastOwn }, "never after the last of the user's own")
        let ownAhead = (0..<(marks.last ?? 0)).filter { !queue.entries[$0].isRecommended }.count - 1
        #expect(ownAhead <= SmartShuffle.lookahead)
    }

    @Test func leavesBlockedArtistsOutOfSeedsAndBatches() {
        var smart = SmartShuffle()
        var queue = queue(20)
        let blocked = Blocked(artists: (0..<20).filter { $0 != 3 }.map { ArtistRef(id: "UC\($0)", name: "Artist \($0)") })
        #expect(smart.topUp(&queue, recent: [], blocked: blocked) == "3")
        let fresh = smart.receive([song("x")], generation: smart.generation, blocked: Blocked(artists: [ArtistRef(id: "UCx", name: "Artist x")]))
        #expect(!fresh, "a batch of only blocked songs brings nothing new")
    }

    @Test func dropsABatchAskedForAnEarlierQueue() {
        var smart = SmartShuffle()
        var queue = queue(20)
        _ = smart.topUp(&queue, recent: [], blocked: Blocked())
        let asked = smart.generation
        smart.reset()
        let result15 = smart.receive([song("r")], generation: asked, blocked: Blocked())
        #expect(!result15)
        #expect(!smart.fetching)
    }

    @Test func anotherQueueAtTheSameRevisionKeepsItsOwnSongsOut() {
        var smart = SmartShuffle()
        var first = queue(20)
        _ = smart.topUp(&first, recent: [], blocked: Blocked())
        smart.reset()
        var second = Queue<Track>(seed: 7)
        second.set(items: (0..<20).map { song("b\($0)") }, start: 0, shuffle: false)
        #expect(first.revision == second.revision)
        _ = smart.topUp(&second, recent: [], blocked: Blocked())
        let fresh = smart.receive([song("b5")], generation: smart.generation, blocked: Blocked())
        #expect(!fresh, "already in the new queue")
    }

    @Test func tracksTriedSeedsSoExhaustedSeedsAreNotRefetched() {
        var smart = SmartShuffle()
        var queue = queue(5)
        var seen: Set<String> = []
        for _ in 0..<5 {
            guard let seed = smart.topUp(&queue, recent: [], blocked: Blocked()) else {
                Issue.record("expected an untried seed")
                return
            }
            #expect(seen.insert(seed).inserted, "each seed tried at most once")
            // Server answered with nothing new
            _ = smart.receive([], generation: smart.generation, blocked: Blocked())
        }
        #expect(smart.topUp(&queue, recent: [], blocked: Blocked()) == nil, "all seeds exhausted, zero further radio requests")

        smart.reset()
        #expect(smart.topUp(&queue, recent: [], blocked: Blocked()) != nil, "reset clears tried seeds")
    }
}
