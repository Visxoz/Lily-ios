import Foundation
import Testing
@testable import YTMCore

@Suite struct SettingsTests {
    @Test func anUnreadableSettingResetsOnlyItself() throws {
        let read = try settings(#"{"youtubeHistory": false, "accent": "beige", "equaliserGains": [1], "volume": 0.5}"#)
        #expect(!read.youtubeHistory, "the opt-out is kept")
        #expect(read.accent == .lily)
        #expect(read.equaliserGains == Array(repeating: 0, count: 10))
    }

    @Test func onlyAnOfferedPlayDelayIsKept() throws {
        #expect(try settings(#"{"playCountsAfter": 60, "historyPaused": true}"#).playCountsAfter == 60)
        #expect(try settings(#"{"playCountsAfter": 45}"#).playCountsAfter == 30)
        #expect(try settings(#"{"historyPaused": true}"#).historyPaused)
        #expect(try settings(#"{"scrobblePercent": 90}"#).scrobblePercent == 90)
        #expect(try settings(#"{"scrobblePercent": 60}"#).scrobblePercent == 50)
    }

    @Test func sixOldEqualiserBandsCarryOverToTen() throws {
        // 31 Hz holds the old lowest, at 60 Hz; 62 Hz is just past it. 250 Hz is about halfway, in octaves,
        // from 150 to 400 Hz.
        #expect(try settings(#"{"equaliserGains": [1, 2, 3, 4, 5, 6]}"#).equaliserGains == [1, 1, 2, 3, 3, 4, 5, 5, 6, 6])
        #expect(try settings(#"{"equaliserGains": [6, 4, 1, 0, 0, 0]}"#).equaliserGains == [6, 6, 4, 2, 1, 0, 0, 0, 0, 0], "Bass boost")
        #expect(try settings(#"{"equaliserGains": [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]}"#).equaliserGains[9] == 10)
        #expect(try settings(#"{"equaliserGains": [-0.4, 0, 0, 0, 0, 0]}"#).equaliserGains[0].sign == .plus, "no -0")
    }

    @Test func albumsByArtistBecomesTheAlbumsSortOnce() throws {
        #expect(try settings(#"{"albumsByArtist": true}"#).librarySorts == [.albums: .artist], "a file from before the sorts")
        #expect(try settings(#"{"albumsByArtist": true, "librarySorts": {}}"#).librarySorts.isEmpty, "saved since, on for artist pages alone")
        #expect(try settings(#"{"albumsByArtist": true, "librarySorts": {"albums": "added"}}"#).librarySorts == [.albums: .added])
        #expect(try settings(#"{"albumsByArtist": false}"#).librarySorts.isEmpty)
        let later = try settings(#"{"librarySorts": {"albums": "year", "songs": "plays", "artists": "year", "radio": "title"}}"#)
        #expect(later.librarySorts == [.albums: .year], "one unknown or not offered loses only itself")
        var base = Settings()
        base.albumsByArtist = true
        let restored = try SettingsBackup.settings(from: Data(#"{"app": "Lily", "version": 1, "settings": {"haptics": false}}"#.utf8), over: base)
        #expect(restored.librarySorts.isEmpty, "a backup naming neither leaves the phone's")
        var sorted = Settings()
        sorted.librarySorts = [.songs: .artist, .albums: .year]
        #expect(String(decoding: try JSONEncoder().encode(sorted), as: UTF8.self).contains(#""librarySorts":{"#), "keyed by list")
        #expect(try roundTripped(sorted) == sorted)
    }

    @Test func librarySortsAcceptSongAlbumAndDurationAndLibraryReversedDecodesResiliently() throws {
        #expect(LibrarySort.listSorts == [.added, .title, .artist, .album, .duration])
        #expect(try settings("{}").libraryReversed.isEmpty)

        let songAlbum = try settings(#"{"librarySorts": {"songs": "album"}}"#)
        #expect(songAlbum.librarySorts == [.songs: .album])
        var songDuration = Settings()
        songDuration.librarySorts = [.songs: .duration]
        songDuration.libraryReversed = [.songs, .albums]
        #expect(try roundTripped(songDuration) == songDuration)

        // Unknown future list names or bad entries drop only themselves
        let resilient = try settings(#"{"libraryReversed": ["songs", "radio", 42, "playlists"]}"#)
        #expect(resilient.libraryReversed == [.songs, .playlists])
        #expect(try settings(#"{"libraryReversed": "songs"}"#).libraryReversed.isEmpty)

        // Backups that don't name libraryReversed keep the phone's existing choices
        var base = Settings()
        base.libraryReversed = [.songs, .albums]
        let backup = Data(#"{"app": "Lily", "version": 1, "settings": {"haptics": false}}"#.utf8)
        let restored = try SettingsBackup.settings(from: backup, over: base)
        #expect(restored.libraryReversed == [.songs, .albums])

        let clearedBackup = Data(#"{"app": "Lily", "version": 1, "settings": {"libraryReversed": []}}"#.utf8)
        let cleared = try SettingsBackup.settings(from: clearedBackup, over: base)
        #expect(cleared.libraryReversed.isEmpty)
    }

    @Test func listSortsKeepTheLatestAndForgetTheDefault() throws {
        let read = try settings(#"""
        {"listSorts": [{"id": "PLa", "by": "title", "reversed": true}, {"id": "PLb", "by": "year", "reversed": false},
         {"id": "PLa", "by": "artist", "reversed": false}, {"id": 5}, {"id": "PLc", "by": "added", "reversed": false}]}
        """#)
        #expect(read.listSorts == [ListSort(id: "PLa", by: .title, reversed: true)], "repeats, bad entries and orders lists lack dropped")
        var kept = Settings()
        for n in 0...Settings.maxListSorts { kept.setListSort("PL\(n)", by: .duration, reversed: false) }
        #expect(kept.listSorts.count == Settings.maxListSorts)
        #expect(kept.listSorts.first?.id == "PL\(Settings.maxListSorts)")
        #expect(!kept.listSorts.contains { $0.id == "PL0" }, "oldest gone")
        kept.setListSort("PL5", by: .added, reversed: false)
        #expect(!kept.listSorts.contains { $0.id == "PL5" } && kept.listSorts.count == Settings.maxListSorts - 1)
        kept.setListSort("PL5", by: .added, reversed: true)
        #expect(kept.listSorts.first == ListSort(id: "PL5", by: .added, reversed: true), "its own order reversed is kept")
        #expect(try roundTripped(kept) == kept)
    }

    @Test func fillsMissingFieldsWithDefaults() throws {
        let read = try settings(#"{"look": "dark", "accent": "artwork", "shuffle": "smart"}"#)
        #expect(read.look == .dark && read.accent == .artwork && read.shuffle == .smart)
        #expect(read.normalise == .normal && !read.crossfade && read.quality == .high)
        #expect(!read.automix, "off until chosen")
        #expect(!read.foldToScrub, "off until asked for")
        #expect(!read.albumsByArtist && read.librarySorts.isEmpty, "YouTube's order until chosen")
        #expect(try settings(#"{"albumsByArtist": true}"#).albumsByArtist)
        #expect(read.pauseOnUnplug, "on until turned off")
        #expect(!read.resumeOnOpen, "off until turned on")
        #expect(try settings(#"{"resumeOnOpen": true}"#).resumeOnOpen)
        #expect(read.haptics, "on until turned off")
        #expect(try !settings(#"{"haptics": false}"#).haptics)
        #expect(read.collapsesBar, "on until turned off")
        #expect(try !settings(#"{"collapsesBar": false}"#).collapsesBar)
        #expect(!read.skipSilence && !read.blockAI && !read.showsTimeRemaining, "off until turned on")
        #expect(try settings(#"{"skipSilence": true}"#).skipSilence)
        #expect(try settings(#"{"blockAI": true}"#).blockAI)
        #expect(try settings(#"{"showsTimeRemaining": true}"#).showsTimeRemaining)
        #expect(read.newReleases == .everyone, "everyone's until chosen")
        #expect(try settings(#"{"newReleases": "yourArtists"}"#).newReleases == .yourArtists)
        #expect(try settings(#"{"newReleases": "friends"}"#).newReleases == .everyone)
        #expect(read.libraryLayout == .grid, "cards until chosen")
        #expect(try settings(#"{"libraryLayout": "list"}"#).libraryLayout == .list)
        #expect(try settings(#"{"libraryLayout": "tiles"}"#).libraryLayout == .grid)
        #expect(read.startTab == .home && read.keepScreenOn == .never, "Home and no kept-on screen until chosen")
        let chosen = try settings(#"{"startTab": "library", "keepScreenOn": "lyrics"}"#)
        #expect(chosen.startTab == .library && chosen.keepScreenOn == .lyrics)
        let unknown = try settings(#"{"startTab": "search", "keepScreenOn": "always"}"#)
        #expect(unknown.startTab == .home && unknown.keepScreenOn == .never, "only an offered one is kept")
        #expect(read.oldestFirstShows.isEmpty, "every show newest first until chosen")
        #expect(try settings(#"{"oldestFirstShows": ["PLquiet"]}"#).oldestFirstShows == ["PLquiet"])
        #expect(read.swipeRight == SwipeAction.none && read.swipeLeft == SwipeAction.addToQueue)
        let swipes = try settings(#"{"swipeRight": "like", "swipeLeft": "sideways"}"#)
        #expect(swipes.swipeRight == SwipeAction.like && swipes.swipeLeft == SwipeAction.addToQueue, "only an offered one is kept")
        #expect(read.animatedArt == .wifi)
        #expect(try settings(#"{"animatedArt": "on"}"#).animatedArt == .on)
        #expect(read.crossfeed == .off && !read.widen && !read.mono && read.balance == 0)
        #expect(read.reverbMix == 0.5 && read.crossfadeCurve == .equalPower)
        #expect(Settings.crossfadeLengths.contains(read.crossfadeSeconds), "a length Settings offers")
        #expect(try roundTripped(read) == read)
    }

    @Test func readsNormaliseFromOlderVersions() throws {
        #expect(try settings(#"{"normalise": false}"#).normalise == .off)
        #expect(try settings(#"{"normalise": true}"#).normalise == .normal)
        var quiet = Settings()
        quiet.normalise = .quiet
        let saved = try JSONEncoder().encode(quiet)
        #expect(String(decoding: saved, as: UTF8.self).contains(#""normalise":"quiet""#))
        #expect(try JSONDecoder().decode(Settings.self, from: saved).normalise == .quiet, "and its own")
    }

    @Test func readsLyricsTranslationFromOlderVersions() throws {
        #expect(Settings().lyricsTranslation == .off)
        #expect(try settings(#"{"lyricsTranslation": false}"#).lyricsTranslation == .off)
        #expect(try settings(#"{"lyricsTranslation": true}"#).lyricsTranslation == .under)
        #expect(try settings(#"{"lyricsTranslation": "only"}"#).lyricsTranslation == .only)
        #expect(try settings(#"{"lyricsTranslation": "sideways"}"#).lyricsTranslation == .off, "not offered")
    }

    @Test func keepsTheLyricsTimingWithinFiveSeconds() throws {
        #expect(Settings().lyricsOffsetTenths == 0 && Settings().fillCensoredLyrics, "unchanged until set")
        #expect(try settings(#"{"lyricsOffsetTenths": -50, "fillCensoredLyrics": false}"#).lyricsOffsetTenths == -50)
        #expect(try settings(#"{"lyricsOffsetTenths": 51}"#).lyricsOffsetTenths == 0, "past the limit")
        #expect(try !settings(#"{"fillCensoredLyrics": false}"#).fillCensoredLyrics)
        #expect(try Settings().lyricPeek && !settings(#"{"lyricPeek": false}"#).lyricPeek)
    }

    @Test func keepsTheBalanceWithinTheSides() throws {
        #expect(try settings(#"{"balance": -0.25, "crossfeed": true, "mono": true}"#).balance == -0.25)
        #expect(try settings(#"{"widen": true}"#).widen)
        #expect(try settings(#"{"balance": 3}"#).balance == 1)
        #expect(try settings(#"{"balance": -3}"#).balance == -1)
    }

    @Test func keepsOnlyAReverbSettingsOffers() throws {
        #expect(Settings().reverb == .off)
        #expect(try settings(#"{"reverb": "hall"}"#).reverb == .hall)
        #expect(try settings(#"{"reverb": "cave"}"#).reverb == .off, "not offered")
        #expect(try settings(#"{"reverbMix": 0.8}"#).reverbMix == 0.8)
        #expect(try settings(#"{"reverbMix": 3}"#).reverbMix == 1)
        #expect(try settings(#"{"reverbMix": -1}"#).reverbMix == 0)
    }

    @Test func readsCrossfeedFromOlderVersions() throws {
        #expect(try settings(#"{"crossfeed": false}"#).crossfeed == .off)
        #expect(try settings(#"{"crossfeed": true}"#).crossfeed == .medium)
        #expect(try settings(#"{"crossfeed": "light"}"#).crossfeed == .light)
        var strong = Settings()
        strong.crossfeed = .strong
        #expect(try roundTripped(strong).crossfeed == .strong, "and its own")
    }

    @Test func keepsOnlyACrossfadeCurveSettingsOffers() throws {
        #expect(try settings(#"{"crossfadeCurve": "smooth"}"#).crossfadeCurve == .smooth)
        #expect(try settings(#"{"crossfadeCurve": "equalpower"}"#).crossfadeCurve == .equalPower)
        #expect(try settings(#"{"crossfadeCurve": "sine"}"#).crossfadeCurve == .equalPower, "not offered")
    }

    @Test func keepsOnlyASpeedSettingsOffers() throws {
        #expect(Settings().speed == 1)
        #expect(try settings(#"{"speed": 1.2}"#).speed == 1.2)
        #expect(try settings(#"{"speed": 1.7}"#).speed == 1, "not offered")
        #expect(try settings(#"{"speed": 1.2}"#).keepsPitch, "kept in a file from before the choice")
        #expect(try !settings(#"{"keepsPitch": false}"#).keepsPitch)
    }

    @Test func speedPresetsSetOnlyWhatTheyNeed() {
        var settings = Settings()
        #expect(settings.speedPreset == nil)
        for preset in SpeedPreset.allCases {
            settings.speedPreset = preset
            #expect(settings.speedPreset == preset && !settings.keepsPitch)
            #expect(Settings.speeds.contains(settings.speed), "else it would be dropped on the next launch")
        }
        settings.speedPreset = nil
        #expect(settings == Settings())
        settings.speedPreset = .slowedReverb
        #expect(settings.reverb == .hall)
        settings.speedPreset = .slowed
        #expect(settings.speedPreset == .slowed && settings.reverb == .off, "its reverb goes with it")
        settings.reverb = .cathedral
        settings.speedPreset = .spedUp
        settings.speedPreset = nil
        #expect(settings.reverb == .cathedral, "the listener's own stays")
        settings.speedPreset = .slowedReverb
        settings.speed = 0.9
        settings.speedPreset = .slowed
        #expect(settings.speedPreset == .slowed && settings.reverb == .off, "never read back as the other after a speed of their own")
        settings.reverb = .hall
        settings.speedPreset = .slowedReverb
        settings.speedPreset = nil
        #expect(settings.reverb == .off, "the hall goes with the preset, whoever chose it")
    }

    @Test func readsLossless() throws {
        #expect(!Settings().lossless)
        #expect(try !settings(#"{"speed": 1.2}"#).lossless, "off in a file from before it")
        #expect(try settings(#"{"lossless": true}"#).lossless)
        var backup = Settings()
        backup.lossless = true
        #expect(!Settings().restoring(backup).lossless, "a backup can't turn it on")
    }

    @Test func keepsOnlyACacheSizeSettingsOffers() throws {
        #expect(Settings.audioCacheSizes.contains(Settings().audioCacheBytes))
        #expect(try settings(#"{"audioCacheBytes": 40000000}"#).audioCacheBytes == 40_000_000, "the old default, kept")
        #expect(try settings(#"{"audioCacheBytes": 0}"#).audioCacheBytes == Settings().audioCacheBytes, "not offered")
    }

    @Test func keepsTheCrossfadeWithinTheLengthsOffered() throws {
        #expect(try settings(#"{"crossfadeSeconds": 10}"#).crossfadeSeconds == 10)
        #expect(try settings(#"{"crossfadeSeconds": 30}"#).crossfadeSeconds == 12)
        #expect(try settings(#"{"crossfadeSeconds": 0.2}"#).crossfadeSeconds == 1)
        #expect(try !settings(#"{"pauseOnUnplug": false}"#).pauseOnUnplug)
    }

    @Test func keepsTheAccountAndPinsAcrossSaves() throws {
        let old = try settings(#"{"look": "dark"}"#)
        #expect(old.account == nil && old.pinned.isEmpty, "none in a file from before they were kept")
        var kept = Settings()
        kept.account = Account(name: "Lily", photo: "https://yt3.ggpht.com/a")
        kept.pinned = [Card(kind: .playlist, id: "LM", title: "Liked music"), Card(kind: .album, id: "MPREb1", title: "Currents")]
        #expect(try roundTripped(kept) == kept)
    }

    @Test func keepsPinsWithTheAccountTheyWereMadeOn() throws {
        let lily = Account(name: "Lily", handle: "@lily")
        var settings = Settings()
        settings.pinned = [Card(kind: .playlist, id: "PL1", title: "Mix")]
        #expect(settings.pins(for: lily).isEmpty && settings.pins(for: nil).isEmpty, "unclaimed pins wait for an account")
        let album = Card(kind: .album, id: "MPREb1", title: "Currents")
        let pinned = settings.togglePin(album, for: lily)
        #expect(pinned && settings.pins(for: lily).count == 2, "unclaimed ones go to the first account seen")
        #expect(settings.pins(for: nil).isEmpty)
        settings.keepPins(for: Account(name: "Lily renamed", handle: "@lily"))
        #expect(settings.pins(for: lily).count == 2, "the same account, renamed")
        #expect(try roundTripped(settings) == settings)
        let unpinned = !settings.togglePin(album, for: lily)
        #expect(unpinned && settings.pinned.count == 1)
        for other in [Account(name: "Lily", handle: "@lily2"), Account(name: "Lily")] {
            var switched = settings
            switched.keepPins(for: other)
            #expect(switched.pinned.isEmpty && switched.pins(for: lily).isEmpty, "another account, though named alike, doesn't see them")
            switched.keepPins(for: lily)
            #expect(switched.pins(for: lily) == settings.pinned, "and they're back on switching back")
        }
        var channelless = Settings()
        channelless.pinned = settings.pinned
        channelless.keepPins(for: Account(name: "Lily"))
        channelless.keepPins(for: Account(name: "Lily"))
        #expect(channelless.pins(for: Account(name: "Lily")).count == 1, "by name between accounts without channels")
        channelless.keepPins(for: Account(name: "Other"))
        #expect(channelless.pinned.isEmpty, "another account without a channel doesn't see them")
    }

    @Test func eachAccountKeepsItsOwnPinsAndFoldersAcrossSwitches() throws {
        let (lily, brand) = (Account(name: "Lily", handle: "@lily"), Account(name: "Lily Music", handle: "@lilymusic"))
        let mix = Card(kind: .playlist, id: "PL1", title: "Mix")
        // An older file, one account's pins and folders, which stay that account's
        let folder = #"{"id": "\#(UUID())", "name": "Chill", "playlists": [{"kind": "playlist", "id": "PL1", "title": "Mix", "subtitle": ""}]}"#
        var phone = try settings(#"{"pinned": [{"kind": "playlist", "id": "PL1", "title": "Mix", "subtitle": ""}], "folders": [\#(folder)], "pinsAccount": {"name": "Lily", "handle": "@lily"}}"#)
        let (lilysPins, lilysFolders) = (phone.pinned, phone.folders)
        #expect(lilysPins == [mix] && lilysFolders.count == 1)

        phone.keepPins(for: brand)
        #expect(phone.pins(for: brand).isEmpty && phone.folders(for: brand).isEmpty, "a new account starts with none")
        let album = Card(kind: .album, id: "MPREb1", title: "Currents")
        _ = phone.togglePin(album, for: brand)
        _ = phone.addFolder(named: "Gym", filing: nil, for: brand)
        let saved = try roundTripped(phone)
        #expect(saved == phone, "parked ones are saved too")

        phone = saved
        phone.keepPins(for: lily)
        #expect(phone.pins(for: lily) == lilysPins && phone.folders(for: lily) == lilysFolders, "switching back brings them back")
        phone.keepPins(for: brand)
        #expect(phone.pins(for: brand) == [album] && phone.folders(for: brand).map(\.name) == ["Gym"])
        #expect(phone.parkedPins.count == 1, "each account parked once")
        let bad = #"{"parkedPins": [{"account": {"name": "A"}, "pinned": [{"kind": "station", "id": "x"}, {"kind": "playlist", "id": "PL1", "title": "Mix", "subtitle": ""}]}, {"pinned": []}]}"#
        #expect(try settings(bad).parkedPins == [ParkedPins(account: Account(name: "A"), pinned: [mix], folders: [])], "a bad pin or entry loses only itself")
    }

    @Test func pinsFromAnOlderFileSignedOutGoToTheFirstAccount() throws {
        var old = try settings(#"{"pinned": ["PL1"]}"#)
        #expect(old.pinsAccount == nil && old.pins(for: nil).isEmpty)
        old.keepPins(for: Account(name: "Lily", handle: "@lily"))
        #expect(old.pins(for: Account(name: "Lily", handle: "@lily")).count == 1)
    }

    @Test func aPinThatWontReadLosesOnlyItself() throws {
        let file = #"{"pinned": [{"kind": "album", "id": "MPREb1", "title": "Currents", "subtitle": ""}, {"kind": "station", "id": "x"}], "pinsAccount": {"name": "Lily"}}"#
        let read = try settings(file)
        #expect(read.pinned.map(\.id) == ["MPREb1"] && read.pinsAccount?.name == "Lily")
        var empty = Settings()
        empty.pinsAccount = Account(name: "Lily")
        #expect(try roundTripped(empty).pinsAccount == empty.pinsAccount, "no pins isn't an older file")
    }

    @Test func foldersFileEachPlaylistOnceForTheirAccount() throws {
        let lily = Account(name: "Lily", handle: "@lily")
        let mix = Card(kind: .playlist, id: "PL1", title: "Mix")
        var phone = Settings()
        #expect(phone.addFolder(named: "  ", filing: mix, for: lily) == nil, "an empty name makes none")
        #expect(phone.addFolder(named: " Chill ", filing: mix, for: lily)?.name == "Chill")
        _ = phone.addFolder(named: "Gym", filing: mix, for: lily)
        #expect(phone.addFolder(named: "Empty", filing: nil, for: lily)?.playlists.isEmpty == true)
        phone.removeFolder(try #require(phone.folders.last).id)
        #expect(phone.folders.map(\.name) == ["Chill", "Gym"] && phone.folders.map(\.playlists.count) == [0, 1], "moved, not copied")
        phone.retitle(playlist: "PL1", to: "Mix 2")
        #expect(phone.folders[1].playlists.map(\.title) == ["Mix 2"])
        phone.unfile(mix)
        #expect(phone.folders.allSatisfy { $0.playlists.isEmpty })
        #expect(try roundTripped(phone) == phone)
        phone.keepPins(for: Account(name: "Lily", handle: "@other"))
        #expect(phone.folders.isEmpty, "another account doesn't see them")
        let file = #"{"folders": [{"id": "\#(UUID())", "name": "A", "playlists": [{"kind": "station", "id": "x"}, {"kind": "playlist", "id": "PL1", "title": "Mix", "subtitle": ""}]}, {"name": "No ID"}]}"#
        let read = try settings(file)
        #expect(read.folders.count == 1 && read.folders[0].playlists == [mix], "a bad playlist or folder loses only itself")
        let page = Page(sections: [.cards(CardSection(title: "Playlists", cards: [mix], layout: .grid, more: .libraryPlaylists))])
        #expect(page.leavingOut(filed: ["PL1"]).sections.count == 1, "kept while it links to more")
        #expect(Page(sections: [.cards(CardSection(title: "", cards: [mix], layout: .grid))]).leavingOut(filed: ["PL1"]).sections.isEmpty)
        let fresh = Card(kind: .playlist, id: "PL1", title: "Mix 3")
        let listing = Page(sections: [.cards(CardSection(title: "", cards: [fresh, mix], layout: .grid))])
        let untitled = Card(kind: .playlist, id: "PL9", title: "")
        #expect(listing.listed([mix, untitled, Card(kind: .album, id: "PL1", title: "Kept")]).map(\.title) == ["Mix 3", "Kept"], "first listed wins, untitled only where listed")
    }

    @Test func keepsPlaylistsPinnedByAnOlderVersion() throws {
        let old = try settings(#"{"pinned": ["LM", "PL1"], "account": {"name": "Lily", "handle": "@lily"}}"#)
        #expect(old.pinned == [Card(kind: .playlist, id: "LM", title: "Liked music"), Card(kind: .playlist, id: "PL1", title: "")])
        #expect(old.pins(for: Account(name: "Lily", handle: "@lily")).count == 2, "the account then signed in's")
    }

    @Test func blocksAnArtistByIDOrName() throws {
        var chosen = Settings()
        let blocked = chosen.toggleBlock(ArtistRef(id: "UC1", name: "Tame Impala"))
        #expect(blocked && chosen.blockedArtists.count == 1)
        let byName = Track(id: "a", title: "Let It Happen", artists: [ArtistRef(id: nil, name: "tame impala")])
        let alias = Track(id: "b", title: "Eventually", artists: [ArtistRef(id: "UC2", name: "Tame Impala")])
        let byID = Track(id: "c", title: "Borderline", artists: [ArtistRef(id: "UC1", name: "Tame Impala & Friends")])
        let other = Track(id: "d", title: "Elephant", artists: [ArtistRef(id: "UC3", name: "Pond")])
        #expect(byName.isBy(anyOf: chosen.blockedArtists), "a row without an ID")
        #expect(alias.isBy(anyOf: chosen.blockedArtists), "another ID for the same name")
        #expect(byID.isBy(anyOf: chosen.blockedArtists))
        #expect(!other.isBy(anyOf: chosen.blockedArtists))
        let blocking = Blocked(artists: chosen.blockedArtists)
        let (kept, index) = [byName, other, byName].removingSongs(by: blocking, sparing: 2)
        #expect(kept.map(\.id) == ["d", "a"] && index == 1, "bar the one chosen")
        #expect([byName, other].leavingOut(blocking).map(\.id) == ["d"])
        let file = #"{"blockedArtists": [{"id": "UC1", "name": "Tame Impala"}, {"id": 3}]}"#
        #expect(try settings(file).blockedArtists == chosen.blockedArtists, "one that won't read loses only itself")
        let unblocked = !chosen.toggleBlock(ArtistRef(id: "UC1", name: "Renamed"))
        #expect(unblocked && chosen.blockedArtists.isEmpty)
    }

    @Test func blocksASongByIDAlone() throws {
        #expect(try settings("{}").blockedSongs.isEmpty, "none in a file from before them")
        var chosen = Settings()
        let song = Track(id: "a", title: "Let It Happen", artists: [ArtistRef(id: "UC1", name: "Tame Impala")], thumbnail: "https://lh3.googleusercontent.com/x")
        let blocked = chosen.toggleBlock(song: song)
        #expect(blocked && chosen.blockedSongs == [Card(kind: .song, id: "a", title: "Let It Happen", subtitle: "Tame Impala")], "no art or track kept")
        #expect(try roundTripped(chosen) == chosen)
        let blocking = Blocked(songs: chosen.blockedSongIDs)
        let video = Track(id: "b", title: "Let It Happen", artists: song.artists)
        #expect(blocking.has(song) && !blocking.has(video) && !blocking.isEmpty)
        let file = #"{"blockedSongs": [{"kind": "song", "id": "a", "title": "Let It Happen", "subtitle": "Tame Impala"}, {"id": 3}]}"#
        #expect(try settings(file).blockedSongs == chosen.blockedSongs, "one that won't read loses only itself")
        let unblocked = !chosen.toggleBlock(song: Track(id: "a", title: "Renamed"))
        #expect(unblocked && chosen.blockedSongs.isEmpty)
    }

    @Test func hidesASpeedDialTileOnceAndSlim() throws {
        #expect(try settings("{}").hiddenFromSpeedDial.isEmpty, "none in a file from before them")
        var chosen = Settings()
        let tile = Card(song: Track(id: "a", title: "Let It Happen", artists: [ArtistRef(id: "UC1", name: "Tame Impala")], thumbnail: "https://lh3.googleusercontent.com/x"))
        chosen.hideFromSpeedDial(tile)
        chosen.hideFromSpeedDial(tile)
        #expect(chosen.hiddenFromSpeedDial == [Card(kind: .song, id: "a", title: "Let It Happen", subtitle: "Tame Impala")], "once, with no art or track")
        #expect(try roundTripped(chosen) == chosen)
    }

    @Test func readsThePlayerButtons() throws {
        let today: Set<PlayerAction> = [.sleepTimer, .airPlay, .lyrics, .upNext]
        #expect(Settings().playerButtons == today)
        #expect(try settings("{}").playerButtons == today, "a file from before them")
        #expect(try settings(#"{"playerButtons": "lyrics"}"#).playerButtons == today, "one that won't read")
        #expect(try settings(#"{"playerButtons": []}"#).playerButtons.isEmpty, "all in the menu")
        var none = Settings()
        none.playerButtons = []
        #expect(try roundTripped(none).playerButtons.isEmpty)
        #expect(try settings(#"{"playerButtons": ["pin", "bogus", 3, "lyrics", "pin"]}"#).playerButtons == [.lyrics, .pin])
        let all = PlayerAction.allCases.reversed().map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
        #expect(try settings(#"{"playerButtons": [\#(all)]}"#).playerButtons == [.sleepTimer, .airPlay, .cast, .lyrics, .upNext], "the first five in order shown")
    }

    @Test func keepsThePlayerButtonsWithinTheRow() {
        var settings = Settings()
        settings.togglePlayerButton(.pin)
        #expect(settings.playerButtons == [.sleepTimer, .airPlay, .lyrics, .upNext, .pin])
        settings.togglePlayerButton(.saveToPlaylist)
        #expect(!settings.playerButtons.contains(.saveToPlaylist), "refused once full")
        settings.togglePlayerButton(.airPlay)
        #expect(!settings.playerButtons.contains(.airPlay), "moved to the menu")
        settings.togglePlayerButton(.saveToPlaylist)
        #expect(settings.playerButtons == [.sleepTimer, .lyrics, .upNext, .saveToPlaylist, .pin])
    }

    @Test func defaultsToLilysOrchidOnBlack() {
        let settings = Settings()
        #expect(settings.accent == .lily && settings.look == .black)
        #expect(Accent.allCases.first == .lily, "offered first")
    }

    @Test func keepsOnlyValidContentLanguageAndRegion() throws {
        #expect(Settings().contentLanguage == nil && Settings().contentRegion == nil)

        let older = try settings(#"{"look": "dark"}"#)
        #expect(older.contentLanguage == nil && older.contentRegion == nil)

        let valid = try settings(#"{"contentLanguage": "ja", "contentRegion": "JP"}"#)
        #expect(valid.contentLanguage == "ja" && valid.contentRegion == "JP")

        let invalid = try settings(#"{"contentLanguage": "zz", "contentRegion": "AD"}"#)
        #expect(invalid.contentLanguage == nil && invalid.contentRegion == nil)

        var chosen = Settings()
        chosen.contentLanguage = "zh-Hant"
        chosen.contentRegion = "TW"
        let saved = try roundTripped(chosen)
        #expect(saved.contentLanguage == "zh-Hant" && saved.contentRegion == "TW")
    }

    @Test func keepsArtistsSparedFromTheAIList() throws {
        #expect(try settings("{}").sparedArtists.isEmpty, "none in a file from before them")
        var chosen = Settings()
        chosen.sparedArtists = [ArtistRef(id: "UC1", name: "Tame Impala"), ArtistRef(id: nil, name: "Pond")]
        #expect(try roundTripped(chosen) == chosen)
        let file = #"{"sparedArtists": [{"id": "UC1", "name": "Tame Impala"}, {"id": 3}, {"name": "Pond"}]}"#
        #expect(try settings(file).sparedArtists == chosen.sparedArtists, "one that won't read loses only itself")
    }
}

@Suite struct HistoryTests {
    @Test func keepsTheNewestPlayOfEachSong() {
        var history = PlayHistory()
        for id in ["a", "b", "a"] { history.record(Track(id: id, title: id)) }
        #expect(history.tracks.map(\.id) == ["a", "b"])
        let newest = Track(id: "0", title: "Newest")
        let long = PlayHistory(tracks: [newest, Track(id: "0", title: "Older")] + (1..<600).map { Track(id: "\($0)", title: "") })
        #expect(long.tracks.first == newest)
        #expect(long.tracks.map(\.id) == (0..<500).map { "\($0)" }, "one each, up to the limit")
    }

    @Test func onlySongsHeardLongEnoughReachSpeedDial() throws {
        var history = PlayHistory()
        history.record(Track(id: "a", title: "a"))
        history.record(Track(id: "b", title: "b"))
        history.markHeard("a")
        #expect(history.heard.map(\.id) == ["a"])
        #expect(history.tracks.count == 2, "both are in the history")
        history.record(Track(id: "a", title: "a"))
        #expect(history.heard.isEmpty, "a skipped replay")
        let saved = try JSONDecoder().decode(PlayHistory.self, from: JSONEncoder().encode(history))
        #expect(saved.skipped == ["a", "b"])
    }

    @Test func aRemovedSongGoesBackWhereItWas() throws {
        var history = PlayHistory()
        for id in ["c", "b", "a"] { history.record(Track(id: id, title: id)) }
        let taken = history.remove("b")
        let removed = try #require(taken)
        #expect(history.tracks.map(\.id) == ["a", "c"] && removed.at == 1)
        let twice = history.remove("b")
        #expect(twice == nil)
        history.markHeard("b")
        history.putBack(removed.track, at: removed.at)
        #expect(history.tracks.map(\.id) == ["a", "b", "c"])
        #expect(history.heard.map(\.id) == ["b"], "heard long enough while it was out")

        let first = history.remove("a")
        let again = try #require(first)
        history.record(Track(id: "a", title: "a"))
        history.putBack(again.track, at: again.at)
        #expect(history.tracks.map(\.id) == ["a", "b", "c"], "played again meanwhile, so not put back twice")
    }

    @Test func aFileFromBeforeSkipsCountsEveryPlayAsHeard() throws {
        let file = try JSONEncoder().encode(["tracks": [Track(id: "a", title: "a")]])
        let old = try JSONDecoder().decode(PlayHistory.self, from: file)
        #expect(old.heard.map(\.id) == ["a"])
    }

    @Test func aSongPushedOutOfTheHistoryLeavesItsSkip() {
        var history = PlayHistory()
        for id in 0...500 { history.record(Track(id: "\(id)", title: "")) }
        #expect(history.tracks.count == 500)
        #expect(!history.skipped.contains("0") && history.skipped.count == 500)
        let trimmed = PlayHistory(tracks: [Track(id: "x", title: "")], skipped: ["x", "gone"])
        #expect(trimmed.skipped == ["x"])
    }

    @Test func searchesKeepTheNewestFiveOnceEach() throws {
        var searches = RecentSearches()
        for q in ["a", "b", "c", "d", "e", "f"] { searches.record(q) }
        #expect(searches.queries == ["f", "e", "d", "c", "b"])
        searches.record("  C ")
        #expect(searches.queries == ["C", "f", "e", "d", "b"])
        searches.record("   ")
        searches.remove("F")
        #expect(searches.queries == ["C", "e", "d", "b"])
        let edited = try JSONDecoder().decode(
            RecentSearches.self, from: Data(#"{"queries":["x","  ","X","y ","a","b","c","d"]}"#.utf8))
        #expect(edited.queries == ["x", "y", "a", "b", "c"], "trimmed, without blanks or repeats, the newest five")
        #expect(edited.played.isEmpty, "a file from before songs were kept still reads")
    }

    @Test func searchPlaysKeepTheNewestEightOnceEach() throws {
        var searches = RecentSearches()
        for id in 0...9 { searches.recordPlay(Track(id: "\(id)", title: "")) }
        let moved = searches.recordPlay(Track(id: "5", title: ""))
        let again = searches.recordPlay(Track(id: "5", title: ""))
        let episode = searches.recordPlay(Track(id: "show", title: "", episode: "1 hr"))
        #expect(moved && !again && !episode, "only a song not already first changes the list")
        #expect(searches.played.map(\.id) == ["5", "9", "8", "7", "6", "4", "3", "2"])
        let saved = try JSONDecoder().decode(RecentSearches.self, from: JSONEncoder().encode(searches))
        #expect(saved.played == searches.played)
    }
}

@Suite struct FileStoreTests {
    @Test func laterSavesWinAndRemovesDelete() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ytm-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        #expect(store.load([String].self, from: .searches) == nil)
        for n in 0..<50 { store.save(["\(n)"], to: .searches) }
        #expect(store.load([String].self, from: .searches) == ["49"])
        store.remove(.searches)
        #expect(store.load([String].self, from: .searches) == nil)
        store.save(Settings(), to: .settings)
        #expect(store.load(Settings.self, from: .settings) == Settings())
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)).sorted() == ["settings.json"])
    }

    @Test func aCopySetAsideGoesWithASaveDroppingIt() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ytm-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let corrupt = Data("{".utf8)
        try corrupt.write(to: directory.appending(path: "files.json"))
        store.setAside(.files, ifMatches: corrupt)
        #expect(store.isSetAside(.files) && !store.exists(.files))
        store.save(["b"], to: .files)
        #expect(store.isSetAside(.files), "a plain save leaves it, as Replay's do")
        store.save(["a"], to: .files, droppingSetAside: true)
        #expect(store.load([String].self, from: .files) == ["a"] && !store.isSetAside(.files), "dropped once the save lands")
    }

    @Test func theFilesListStaysOutOfBackupsThroughEachWrite() {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ytm-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        let excluded = { (file: String) in
            (try? directory.appending(path: file).resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup
        }
        for n in 0..<2 {
            store.save(["\(n)"], to: .files)
            store.save(["\(n)"], to: .searches)
            #expect(store.load([String].self, from: .files) == ["\(n)"])
            #expect(excluded("files.json") == true && excluded("searches.json") == false)
        }
    }

    @Test func readStatusCombinesReadExistenceAndSetAsideInOnePass() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ytm-status-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)

        let missing = try #require(store.readStatus([String].self, from: .files))
        #expect(missing.value == nil && !missing.exists && !missing.setAside)

        store.save(["a"], to: .files)
        let valid = try #require(store.readStatus([String].self, from: .files))
        #expect(valid.value == ["a"] && valid.exists && !valid.setAside)

        try Data("{".utf8).write(to: directory.appending(path: "downloads.json"))
        let corrupt = try #require(store.readStatus([String].self, from: .downloads, settingAside: true))
        #expect(corrupt.value == nil && corrupt.exists && corrupt.setAside)
        #expect(store.isSetAside(.downloads))

        // Locked file returns nil so callers never overwrite it
        let path = directory.appending(path: "files.json").path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        #expect(store.readStatus([String].self, from: .files) == nil)
    }

    @Test func sessionBatchAdoptionAndConditionalSetAsideGuardAgainstConcurrentWrites() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ytm-races-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)

        // A full save between `loadSessionData` and `adoptSessionBatch`, even a failed one, prevents adopting a stale batch
        let batch = UUID()
        let ticket = store.loadSessionData().ticket
        // A file where the folder goes fails the write
        try Data().write(to: directory)
        store.saveSessionFull(["new"], batch: UUID())
        #expect(!store.exists(.session) && store.didSessionFullFail)
        try FileManager.default.removeItem(at: directory)
        store.adoptSessionBatch(batch, ticket: ticket)
        store.saveSessionState(["delta"], batch: batch)
        #expect(!store.exists(.sessionState), "stale batch must not be adopted after a newer save")

        // Conditional setAside leaves a newly saved valid file intact when bytes no longer match the corrupt read
        let corrupt = Data("{".utf8)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try corrupt.write(to: directory.appending(path: "files.json"))
        store.save(["valid"], to: .files)
        store.setAside(.files, ifMatches: corrupt)
        #expect(!store.isSetAside(.files))
        #expect(store.load([String].self, from: .files) == ["valid"])

        // When bytes still match the corrupt read, conditional setAside moves it aside cleanly
        try corrupt.write(to: directory.appending(path: "downloads.json"))
        store.setAside(.downloads, ifMatches: corrupt)
        #expect(store.isSetAside(.downloads))
        #expect(!store.exists(.downloads))

        // `excludeFromBackups()` clears cached resource values so an atomically replaced file is still marked excluded
        var target = directory.appending(path: "replaced.json")
        try Data("first".utf8).write(to: target)
        target.excludeFromBackups()
        _ = try? target.resourceValues(forKeys: [.isExcludedFromBackupKey])
        try Data("second".utf8).write(to: target, options: .atomic)
        target.excludeFromBackups()
        target.removeCachedResourceValue(forKey: .isExcludedFromBackupKey)
        #expect((try? target.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true)
    }
}
