import Foundation
import Testing
@testable import YTMPlayback

@MainActor
struct CastSeekTests {
    @Test func holdsTheBarUntilTheReceiverTakesASeek() {
        let seek = (at: ContinuousClock.now, to: 120.0)
        #expect(PlayerController.holdsSeek(seek, at: 45, otherSong: false, now: seek.at), "a stale status naming no song")
        #expect(!PlayerController.holdsSeek(seek, at: 45, otherSong: true, now: seek.at), "another song's")
        #expect(!PlayerController.holdsSeek(seek, at: 120.5, otherSong: false, now: seek.at), "near the target")
        #expect(!PlayerController.holdsSeek(seek, at: 45, otherSong: false, now: seek.at + .seconds(3)), "past the window")
    }
}
