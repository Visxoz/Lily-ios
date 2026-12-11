import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct QueueOptionTests {
    private func queue(_ ids: String...) -> Queue<Track> {
        var queue = Queue<Track>(seed: 42)
        queue.set(items: ids.map { song($0) }, start: 0, shuffle: false)
        return queue
    }

    @Test func addToQueueLeavesOutSongsAlreadyWaiting() {
        var q = queue("a", "b", "c")
        let added = q.enqueueUnique([song("b"), song("d"), song("d")], next: false)
        #expect(added.map(\.id) == ["d"])
        #expect(q.items.map(\.id) == ["a", "d", "b", "c"])
    }

    @Test func playNextMovesAWaitingSongUp() {
        var q = queue("a", "b", "c")
        let added = q.enqueueUnique([song("c")], next: true)
        #expect(added.map(\.id) == ["c"])
        #expect(q.items.map(\.id) == ["a", "c", "b"])
        #expect(q.queuedIndices == [1])
    }

    @Test func theSongPlayingIsNotWaiting() {
        var q = queue("a", "b")
        let added = q.enqueueUnique([song("a")], next: false)
        #expect(added.map(\.id) == ["a"])
        #expect(q.items.map(\.id) == ["a", "a", "b"])
    }

    @Test func tappingASongKeepsTheQueueWhenAsked() async {
        let rig = await started().play(songs("a", "b", "c"))
        rig.settings.value.tapKeepsQueue = true
        rig.player.play(TrackSection(title: "", tracks: songs("x", "y"), mode: .section), at: 1)
        await rig.settle()
        #expect(rig.player.current?.id == "y")
        #expect(rig.player.queue.items.map(\.id) == ["a", "y", "b", "c"])
    }

    @Test func tappingASongReplacesTheQueueByDefault() async {
        let rig = await started().play(songs("a", "b"))
        rig.player.play(TrackSection(title: "", tracks: songs("x", "y"), mode: .section), at: 1)
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["x", "y"])
    }
}
