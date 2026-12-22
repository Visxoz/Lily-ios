import Testing
import YTMCore
@testable import YTMPlayback

struct JamRoomTests {
    private func entry(_ number: UInt32) -> JamEntry {
        JamEntry(entryID: number, videoID: "abcdefghijk", title: "Song", artist: "", durationS: 60, isVideo: false, addedBySlot: 0)
    }

    @Test func pendingAwayRemovedAndUnprivilegedSlotsCannotControlTheHost() {
        var room = JamRoom()
        #expect(room.approve(0) == false)
        #expect(room.connected(1, true) == false)
        #expect(room.approve(1) == true)
        #expect(!room.allows(1))
        #expect(room.connected(1, true) == true)
        #expect(room.update([entry(1), entry(2)]) == true)
        for action in [JamAction.play, .pause, .seek(ms: 10), .next, .previous, .jump(entryID: 2), .add(videoID: "abcdefghijk", next: false)] {
            let result = room.check(action, from: 1, against: 1, current: 1, permissions: [], at: 0)
            #expect(result == .refuse(.permission))
        }
        let stale = room.check(.next, from: 1, against: 1, current: 2, permissions: .control, at: 1)
        #expect(stale == .refuse(.stale))
        let unknown = room.check(.jump(entryID: 3), from: 1, against: 1, current: 1, permissions: .control, at: 1)
        #expect(unknown == .refuse(.stale))
        let valid = room.check(.jump(entryID: 2), from: 1, against: 1, current: 1, permissions: .control, at: 1)
        #expect(valid == .allow)
        #expect(room.connected(1, false) == true)
        #expect(!room.allows(1))
        #expect(room.connected(1, true) == true)
        for i in 1...4 {
            let result = room.check(.resync, from: 1, against: 0, current: nil, permissions: [], at: 1)
            #expect(result == (i == 4 ? .refuse(.limit) : .allow))
        }
        let later = room.check(.resync, from: 1, against: 0, current: nil, permissions: [], at: 5_001)
        #expect(later == .allow)
        room.remove(1)
        #expect(!room.allows(1))
    }

    @Test func quotasCountOnlyWaitingSongsEvenAfterEdits() {
        var queue = Queue<Track>()
        queue.append(contentsOf: [song("first")])
        var room = JamRoom()
        #expect(room.approve(1) == true)
        #expect(room.connected(1, true) == true)
        queue.enqueue((1...5).map { song("song \($0)") }, next: false, from: room.origin(1))
        #expect(room.refusal(for: "song 2", from: 1, queue: queue) == .duplicate)
        #expect(room.refusal(for: "new", from: 1, queue: queue) == .limit)
        queue.advance(user: true, repeat: .off)
        #expect(room.refusal(for: "new", from: 1, queue: queue) == nil)
        queue.enqueue((1...46).map { song("more \($0)") }, next: false, from: room.origin(2))
        #expect(room.refusal(for: "new", from: 1, queue: queue) == .limit)
        queue.clearUpcoming()
        #expect(room.refusal(for: "new", from: 1, queue: queue) == nil)
    }

    @Test func aGuestCantKeepTheHostLookingUpSongs() {
        var room = JamRoom()
        #expect(room.approve(1) == true)
        #expect(room.connected(1, true) == true)
        func add(at now: Int64) -> JamRoom.Decision {
            room.check(.add(videoID: "abcdefghijk", next: false), from: 1, against: 0, current: nil, permissions: .add, at: now)
        }
        for second in 0..<10 { #expect(add(at: Int64(second) * 2_000) == .allow) }
        #expect(add(at: 20_000) == .refuse(.limit))
        #expect(add(at: 60_000) == .allow)
    }

    @Test func windowSlidesOnlyWhenNeededAndDoesNotExposePastSongsOnJoin() {
        var room = JamRoom()
        let list = (0..<42).map { entry(UInt32($0)) }
        #expect(room.update(Array(list.prefix(21))) == true)
        #expect(room.update(Array(list[1...21])) == false)
        #expect(room.update(Array(list[15...35])) == false)
        #expect(room.update(Array(list[16...36])) == true)
        #expect(room.update(Array(list[17...37]), fresh: true) == true)
        #expect(room.window.first?.entryID == 17)
        #expect(room.revision == 3)
    }

    @Test func publishingToleratesClockCorrectionsAndSkipsEquivalentPositions() {
        var room = JamRoom()
        func state(_ position: UInt32, _ time: Int64, playing: Bool = true) -> JamState {
            JamState(queueRev: 1, entryID: 2, positionMs: position, atRelayMs: time, playing: playing)
        }
        #expect(room.changed(state(0, 5)) == true)
        #expect(room.changed(state(1_100, 1_005)) == false)
        #expect(room.changed(state(1_101, 1_005)) == true)
        #expect(room.changed(state(1_101, 1_005, playing: false)) == true)
        #expect(room.changed(state(1_101, .max, playing: false)) == false)
        #expect(room.changed(state(1_101, .max)) == true)
        #expect(room.changed(state(1_101, 0)) == true)
    }
}
