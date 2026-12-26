import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct JamHostSeekTests {
    @Test func aGuestSeeksBeforeTheSongsLengthIsKnown() async throws {
        let id = "ABCDEFGHIJK"
        let guest = JamMember(slot: 1, name: "Ada")
        let rig = await started()
        // Held, so nothing here can settle until its release
        rig.music.set { $0.held = [id] }
        rig.player.play([Track(id: id, title: "Undated", duration: nil)])
        try await waitFor { rig.music.calls.contains("stream \(id)") }

        let link = FakeJam()
        rig.player.connectJam(link, hosting: "Host")
        link.emit(.hosting(JamInvite(hostKey: Data(repeating: 44, count: 32))))
        link.emit(.knock(guest))
        try await waitFor { rig.player.jam?.pending == [guest] }
        rig.player.decideJamRequest(1, approve: true)
        link.emit(.joined(guest))
        try await waitFor { rig.player.jam?.members.last == guest }
        rig.player.setJamPermission(.control, allowed: true)

        let seeks = rig.player.lastSeek.count
        link.emit(.message(.request(entryID: 0, action: .seek(ms: 90_000)), from: 1))
        try await waitFor { rig.player.lastSeek.count > seeks }
        #expect(rig.player.playback.duration == 0 && rig.player.currentTime == 90)

        rig.music.release(id)
        await rig.settle()
        #expect(rig.audio.played.last?.from == 90)
        rig.player.leaveJam()
    }
}
