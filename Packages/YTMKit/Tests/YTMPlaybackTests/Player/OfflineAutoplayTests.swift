import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct OfflineAutoplayTests {
    private func download(_ ids: String..., in rig: Rig) {
        for id in ids {
            rig.player.downloads.index.songs[id] = DownloadedSong(track: song(id), stream: FakeMusic.stream(id), added: .now)
        }
    }

    @Test func offlineAutoplayPlaysOnThroughTheDownloadsOnceEach() async {
        let rig = await started()
        download("a", "b", "c", "z", in: rig)
        rig.settings.value.blockedSongs = [Card(kind: .song, id: "z", title: "", subtitle: "")]
        rig.player.downloads.follow(online: false, metered: false)
        rig.music.set { $0.failing = ["radio a", "radio b", "radio c"] }
        await rig.play(songs("a"))
        rig.player.handle(.finished)
        await rig.settle()
        #expect(Set(rig.player.queue.items.map(\.id)) == ["a", "b", "c"], "the blocked download left out")
        #expect(rig.player.current.map { ["b", "c"].contains($0.id) } == true)

        for _ in 0..<2 {
            await rig.soundStarts()
            rig.player.handle(.finished)
            await rig.settle()
        }
        #expect(rig.player.queue.count == 3, "a second queue end adds none again")
        #expect(!rig.player.isPlaying)
    }

    @Test func offlineTheDownloadsJoinAsTheLastSongNearsItsEnd() async {
        let rig = await started()
        download("a", "b", in: rig)
        rig.player.downloads.follow(online: false, metered: false)
        rig.music.set { $0.failing = ["radio a"] }
        await rig.play(songs("a"))
        await rig.tick(at: 100)
        #expect(rig.music.calls.contains("radio a"))
        #expect(rig.player.queue.items.map(\.id) == ["a", "b"])
    }

    @Test func onlineAFailedRadioStillStops() async {
        let rig = await started()
        download("a", "b", in: rig)
        rig.music.set { $0.failing = ["radio a"] }
        await rig.play(songs("a"))
        rig.player.handle(.finished)
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["a"])
        #expect(!rig.player.isPlaying)
    }
}
