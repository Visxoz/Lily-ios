import Foundation
import Observation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct BackupDataTests {
    private func extra(_ json: String) throws -> BackupData? {
        try SettingsBackup.read(Data(json.utf8), over: Settings(), with: BackupData.self).extra
    }

    @Test func anOlderFileRestoresItsSettingsAlone() throws {
        let read = try SettingsBackup.read(
            Data(#"{"app": "Lily", "version": 1, "settings": {"haptics": false}}"#.utf8), over: Settings(), with: BackupData.self
        )
        #expect(!read.settings.haptics)
        #expect(read.extra == nil)
    }

    @Test func unknownSectionsAreSkippedButABrokenOneFailsTheWholeFile() throws {
        let known = try #require(try extra(#"{"app": "Lily", "version": 1, "settings": {"haptics": false}, "data": {"future": [1], "lyrics": {"songs": []}}}"#))
        #expect(known.sections == [.lyrics])
        #expect(throws: YTMError.self) {
            try extra(#"{"app": "Lily", "version": 1, "settings": {"haptics": false}, "data": {"episodes": "nope"}}"#)
        }
    }

    @Test func lyricsPicksLockedAtLaunchAreLeftOut() async throws {
        let directory = URL.temporaryDirectory.appending(path: "ytm-backup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        var picks = LyricsPicks()
        picks["a"] = LyricsPick(wrong: [.youtube])
        store.save(picks, to: .lyrics)
        #expect(store.load(LyricsPicks.self, from: .lyrics)?["a"] == picks["a"])
        let path = directory.appending(path: "lyrics.json").path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        let rig = await started(Rig(store: store))
        let backup = await BackupData([.lyrics], player: rig.player, locals: LocalLibraryStore(store: store))
        #expect(backup.sections.isEmpty, "an empty section would wipe the real picks on restore")
    }

    @Test func restoredPicksDropTheKeptLyricsTheyChange() async throws {
        let rig = await started()
        let kept = rig.player.downloads.lyrics
        for id in ["a", "b", "c"] { kept.save(Lyrics(lines: [id]), for: id) }
        // Its old source had nothing, so it's to be asked again
        rig.player.lyricsPicks["d"] = LyricsPick(source: .lrclib)
        kept.asked = ["a", "b", "c", "d"]
        var picks = LyricsPicks()
        picks["a"] = LyricsPick(wrong: [.youtube])
        picks["b"] = LyricsPick(tenths: 5)
        let file = try SettingsBackup.data(of: Settings(), with: ["lyrics": picks])
        let read = try #require(try SettingsBackup.read(file, over: Settings(), with: BackupData.self).extra)
        read.restore(player: rig.player, locals: LocalLibraryStore(store: rig.store))
        #expect(kept.saved == ["b", "c"] && kept.asked == ["b", "c"])
        #expect(await kept.read("a") == nil, "asked for again from the restored pick")
    }

    @Test func tickedSectionsReplaceAnotherPhonesOnRestore() async throws {
        let phone = await started()
        let locals = LocalLibraryStore(store: phone.store)
        await locals.load()
        locals.edit { $0.create("Mine", with: songs("a")) }
        phone.player.replay.add(song("a"), plays: 1, seconds: 200, startedAt: .now)
        phone.player.lyricsPicks["a"] = LyricsPick(wrong: [.youtube])
        phone.player.versionPicks?.pick(song("live"), for: song("b"))
        let episode = Track(id: "e", title: "Episode", artists: [ArtistRef(id: nil, name: "Show")], duration: 3600, episode: "", showId: "PLshow")
        phone.player.episodes.leave(episode, at: 600, length: 3600)
        let ticked = await BackupData(Set(BackupSection.allCases), player: phone.player, locals: locals)
        let file = try SettingsBackup.data(of: Settings(), with: ticked)

        let other = await started()
        let otherLocals = LocalLibraryStore(store: other.store)
        await otherLocals.load()
        otherLocals.edit { $0.create("Theirs", with: songs("z")) }
        let read = try #require(try SettingsBackup.read(file, over: Settings(), with: BackupData.self).extra)
        #expect(read.sections == BackupSection.allCases)
        let episodeChanged = ObservedChange()
        withObservationTracking {
            _ = other.player.hasPlace(episode)
        } onChange: {
            episodeChanged.mark()
        }
        read.restore(player: other.player, locals: otherLocals)

        #expect(episodeChanged.happened, "restoring episodes notifies views observing episode state")
        #expect(otherLocals.library.playlists.map(\.title) == ["Mine"])
        #expect(other.store.load(LocalLibrary.self, from: .locals) == otherLocals.library, "saved at once")
        #expect(await other.player.replay.backup()?.isEmpty == false)
        #expect(other.player.lyricsPicks["a"] == LyricsPick(wrong: [.youtube]))
        #expect(other.player.versionPicks?.version(of: "b")?.id == "live")
        #expect(other.player.episodes == phone.player.episodes)
    }
}
