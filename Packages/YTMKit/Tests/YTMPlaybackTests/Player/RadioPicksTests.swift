import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct RadioPicksTests {
    @Test func leavesOutSongsHeardTooLongOrVideosAsAsked() {
        var heard = HeardSongs()
        heard.insert("a")
        var unknown = song("u")
        unknown.duration = nil
        var episode = song("e")
        episode.episode = "Nov 17"
        let radio = [song("a"), song("long", seconds: 601), song("v", video: true), episode, unknown, song("ok", seconds: 600)]
        #expect(radio.radioPicks(heard: heard, maxMinutes: 10, songsOnly: true).map(\.id) == ["u", "ok"])
        #expect(radio.radioPicks(heard: heard, maxMinutes: 0, songsOnly: false).map(\.id) == ["long", "v", "e", "u", "ok"])
    }

    @Test func heardSongsComeBackBeforeTheSettingsGiveWay() {
        var heard = HeardSongs()
        heard.insert("a")
        #expect([song("a"), song("v", video: true)].radioPicks(heard: heard, maxMinutes: 5, songsOnly: true).map(\.id) == ["a"])
    }

    @Test func aRadioTheSettingsWouldEmptyPlaysWhole() {
        #expect([song("long", seconds: 400), song("v", video: true)].radioPicks(heard: HeardSongs(), maxMinutes: 5, songsOnly: true).map(\.id) == ["long", "v"])
    }

    @Test func aPlaylistsRadioAllBlockedSaysSo() async {
        let rig = await started()
        var toasts = rig.player.toasts.makeAsyncIterator()
        rig.settings.value.blockedArtists = [ArtistRef(id: "UCa", name: "Artist a")]
        rig.player.apply(rig.settings.value)
        rig.music.set { $0.radios["RD"] = songs("a") }
        await rig.player.startRadio(playlistId: "RD")
        #expect(await toasts.next() == "Every song here is blocked or filtered out")
    }

    @Test func forgetsTheFirstHeardPastTheLimit() {
        var heard = HeardSongs()
        for i in 0...HeardSongs.limit { heard.insert("\(i)") }
        #expect(!heard.contains("0") && heard.contains("1") && heard.contains("\(HeardSongs.limit)"))
    }

    @Test func aSongsRadioLeavesOutSongsHeardThisSessionButTheSongItself() async {
        let rig = await started().play(songs("x", "a"))
        rig.player.jump(to: 1)
        await rig.settle()
        await rig.soundStarts()
        rig.music.set { $0.radios["a"] = songs("x", "b") }
        rig.player.startRadio(from: song("a"))
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["a", "b"])
    }

    @Test func aPlaylistsRadioFollowsTheRadioSettings() async {
        let rig = await started()
        rig.settings.value.radioMaxMinutes = 10
        rig.settings.value.radioSongsOnly = true
        rig.music.set { $0.radios["RD"] = [song("long", seconds: 900), song("v", video: true), song("ok")] }
        await rig.player.startRadio(playlistId: "RD")
        await rig.settle()
        #expect(rig.player.queue.items.map(\.id) == ["ok"])
    }
}
