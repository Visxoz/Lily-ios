import Foundation
import Testing
@testable import YTMCore

@Suite struct PlaylistEditsTests {
    /// An own playlist's page of `entries`, with 500 songs more than it holds.
    private func page(_ entries: [String]) -> Page {
        let tracks = entries.map { Track(id: "video\($0)", title: $0, duration: 60) }.map { track -> Track in
            var track = track
            track.setVideoId = track.title
            return track
        }
        var header = PageHeader(title: "Mine", meta: Formatting.playlistMeta(count: entries.count + 500, tracks: tracks))
        header.count = entries.count + 500
        return Page(header: header, sections: [.tracks(TrackSection(title: "", tracks: tracks, mode: .section))])
    }

    private func order(_ page: Page) -> [String] {
        page.headerTracks.compactMap(\.setVideoId)
    }

    @Test func movesBeforeTheSongThenThere() {
        var p = page(["a", "b", "c", "d"])
        #expect(p.successor(from: 3, to: 0) == .before("a"))
        #expect(p.successor(from: 0, to: 2) == .before("d"))
        #expect(p.successor(from: 0, to: 3) == nil, "the page's end isn't the playlist's: it has 500 more")
        var whole = page(["a", "b"])
        whole.header?.count = 2
        #expect(whole.successor(from: 0, to: 1) == .end)
        if case .tracks(var section) = whole.sections[0] {
            section.tracks[0].setVideoId = nil
            whole.sections[0] = .tracks(section)
        }
        #expect(whole.successor(from: 1, to: 0) == nil, "no entry ID to go by")

        let before = p.successor(from: 3, to: 0)?.entry
        let moved = p.shiftEntry("d", before: before, at: 0)
        #expect(moved?.from == 3 && moved?.to == 0 && moved?.next == nil)
        #expect(order(p) == ["d", "a", "b", "c"])
        // Undone, it goes back to the end, where nothing followed it.
        let undone = p.shiftEntry("d", before: nil, at: 3)
        #expect(undone?.from == 0 && undone?.to == 3 && undone?.next == "a")
        #expect(order(p) == ["a", "b", "c", "d"])
        #expect(p.header?.meta.hasPrefix("504 songs") == true)
    }

    @Test func setsAPlaylistsNameAndDescription() throws {
        #expect(try YTMusic.detailsActions(title: nil, description: nil).isEmpty)
        #expect(throws: YTMError.self) { try YTMusic.detailsActions(title: "  ", description: "x") }
        let both = try YTMusic.detailsActions(title: " Road trip ", description: " Long drives\n")
        #expect(both.first?["playlistName"] == "Road trip")
        #expect(both.last == ["action": "ACTION_SET_PLAYLIST_DESCRIPTION", "playlistDescription": "Long drives"])
        #expect(try YTMusic.detailsActions(title: nil, description: "").count == 1, "an empty description clears it")
    }

    @Test func removesAndPutsBackByEntry() throws {
        var p = page(["a", "b", "c"])
        let removed = p.takeEntry("b")
        let taken = try #require(removed)
        #expect(taken.at == 1 && taken.next == "c")
        #expect(order(p) == ["a", "c"])
        #expect(p.header?.meta.hasPrefix("502 songs") == true && p.header?.count == 502)
        let again = p.takeEntry("b")
        #expect(again == nil, "already gone")

        // A song removed before it meanwhile doesn't put it out of place.
        _ = p.takeEntry("a")
        let back = p.putEntry(taken.track, before: taken.next, at: taken.at)
        #expect(back == 0)
        #expect(order(p) == ["b", "c"])
        // With what followed it gone too, it goes back where it was.
        var q = page(["a", "c"])
        _ = q.takeEntry("c")
        let there = q.putEntry(taken.track, before: "c", at: 1)
        #expect(there == 1)
        #expect(order(q) == ["a", "b"])
        // A fresh copy that still holds it isn't given it twice.
        let twice = q.putEntry(taken.track, before: nil, at: 0)
        #expect(twice == nil)
        #expect(order(q) == ["a", "b"])
    }

    @Test func restoresScatteredEntriesAfterAPartialRefresh() throws {
        var original = page(["a", "b", "c", "d", "e", "f", "g"])
        let removed = original.takeEntries(["a", "c", "f", "g"])
        let taken = try #require(removed)
        var refreshed = page(["b", "c", "x"])
        let restored = refreshed.putEntries(taken + taken)
        #expect(restored == 3)
        #expect(order(refreshed) == ["a", "b", "c", "x", "f", "g"])
        #expect(refreshed.header?.count == 506)

        let reversed = original.putEntries(taken.reversed())
        #expect(reversed == 4)
        #expect(order(original) == ["a", "b", "d", "c", "e", "g", "f"])
    }

    /// `PageModel.edit` takes them off the sorted list rather than sorting what is left
    @Test(arguments: LibrarySort.allCases, [false, true]) func takingSongsKeepsASortedListInOrder(by: LibrarySort, reversed: Bool) {
        let titles = ["Zebra", "alpha", "Beta", "Beta", "Éclair", "eclair", "Song 10", "Song 9", "", "Beta"]
        let tracks = titles.enumerated().map { at, title in
            var track = Track(
                id: "video\(at)", title: title, artists: [ArtistRef(id: nil, name: ["Muse", "Blur", ""][at % 3])],
                album: at % 4 == 0 ? nil : AlbumRef(id: "al", name: "Album \(at % 2)"), duration: at % 5 == 0 ? nil : 60 * (at % 3)
            )
            track.setVideoId = "e\(at)"
            track.uploadEntity = "u\(at)"
            return track
        }
        let page = Page(header: PageHeader(title: "Mine"), sections: [.tracks(TrackSection(title: "", tracks: tracks, mode: .section))])
        let sort = ListSort(id: "list", by: by, reversed: reversed)
        let changes: [(inout Page) -> Void] = [
            { _ = $0.takeEntry("e3") }, { _ = $0.takeEntries(["e0", "e2", "e5", "e9"]) }, { _ = $0.takeUpload("u4") },
        ]
        for change in changes {
            var (source, sorted) = (page, page.sorted(sort))
            change(&source)
            change(&sorted)
            #expect(sorted.sections == source.sorted(sort).sections)
            #expect(sorted.headerTracks.count < tracks.count)
        }
    }

    @Test func findsDuplicatesAndTakesThemOutAndBackInOneGo() throws {
        func entry(_ entry: String?, _ id: String, _ title: String, _ duration: Int?, by artist: String = "Tame Impala") -> Track {
            var track = Track(id: id, title: title, artists: [ArtistRef(id: nil, name: artist)], duration: duration)
            track.setVideoId = entry
            return track
        }
        let tracks = [
            entry("a", "song0000001", "Let It Happen", 467),
            entry("b", "song0000001", "Let It Happen", 467),
            entry("c", "video000001", "let it happen", 469),
            entry("d", "video000002", "Let It Happen", 470),
            entry("e", "song0000002", "Let It Happen (Live)", 467),
            entry("f", "song0000003", "Let It Happen", nil),
            entry("g", "song0000004", "Let It Happen", 467, by: "Someone Else"),
            entry(nil, "song0000001", "Let It Happen", 467),
        ]
        var header = PageHeader(title: "Mine", meta: Formatting.playlistMeta(count: tracks.count, tracks: tracks))
        header.count = tracks.count
        var p = Page(header: header, sections: [.tracks(TrackSection(title: "", tracks: tracks, mode: .section))])
        let extras = p.duplicates
        #expect(extras.compactMap(\.setVideoId) == ["b", "c"], "3 s apart, live, unknown length, another artist and no entry all stay")

        let removed = p.takeEntries(Set(extras.compactMap(\.setVideoId)))
        let taken = try #require(removed)
        #expect(taken.map { $0.at } == [1, 2])
        #expect(order(p) == ["a", "d", "e", "f", "g"] && p.header?.count == 6)
        #expect(p.duplicates.isEmpty)
        let again = p.takeEntries(["b"])
        #expect(again == nil, "already gone")

        let back = p.putEntries(taken)
        #expect(back == 2)
        #expect(order(p) == ["a", "b", "c", "d", "e", "f", "g"] && p.header?.count == 8)
        let twice = p.putEntries(taken)
        #expect(twice == nil, "a fresh copy that holds them isn't given them twice")
    }

    /// iOS keeps a stack of pages per tab, with no Forward, so this is Windows's test for Back alone.
    @Test func forgetsADeletedPageAndTheRepeatsItLeaves() {
        let routes = { (ids: [String]) in ids.map(Route.playlist) }
        #expect(Route.forgetting(.playlist("p"), in: routes(["x", "a", "p", "a"])) == routes(["x", "a"]))
        #expect(Route.forgetting(.playlist("p"), in: routes(["x", "a", "p"])) == routes(["x", "a"]), "shown, it goes back to the page before")
        #expect(Route.forgetting(.playlist("p"), in: routes(["p", "p"])).isEmpty)
    }

    @Test func carriesTheLibraryStateOntoAnOlderCopy() {
        var live = PageHeader(title: "Revival")
        live.saved = true
        live.playlistId = "OLAK"
        var fetched = live
        fetched.saved = false
        let carried = Page(header: fetched, sections: []).keepingLibraryState(of: Page(header: live, sections: []))
        #expect(carried.header?.saved == true)

        var page = Page(header: fetched, sections: [])
        let other = page.setInLibrary(subscribe: false, id: "other", on: true)
        let subscribing = page.setInLibrary(subscribe: true, id: "OLAK", on: true)
        #expect(!other && !subscribing && page.header?.saved == false, "another album's ID, and nothing to subscribe to")
        let saving = page.setInLibrary(subscribe: false, id: "OLAK", on: true)
        #expect(saving && page.header?.saved == true)
    }

    /// `music/get_queue`'s answer as masked, its toggles in the order YouTube gives them
    private func queued(_ icon: String, _ toggled: String, wrapped: Bool) throws -> JSON {
        let song = #"""
        {"playlistPanelVideoRenderer":{"menu":{"menuRenderer":{"items":[
          {"toggleMenuServiceItemRenderer":{"defaultIcon":{"iconType":"\#(icon)"},
            "defaultServiceEndpoint":{"feedbackEndpoint":{"feedbackToken":"first"}},
            "toggledServiceEndpoint":{"feedbackEndpoint":{"feedbackToken":"second"}}\#(toggled)}},
          {"toggleMenuServiceItemRenderer":{"defaultIcon":{"iconType":"KEEP"},
            "defaultServiceEndpoint":{"feedbackEndpoint":{"feedbackToken":"pin"}},
            "toggledServiceEndpoint":{"feedbackEndpoint":{"feedbackToken":"unpin"}}}}]}}}}
        """#
        let content = wrapped ? #"{"playlistPanelVideoWrapperRenderer":{"primaryRenderer":\#(song)}}"# : song
        return try json(#"{"queueDatas":[{"content":\#(content)}]}"#)
    }

    @Test func readsWhetherASongIsInTheLibrary() throws {
        let read = { (icon: String, toggled: String, wrapped: Bool) in SongLibrary(queue: try self.queued(icon, toggled, wrapped: wrapped)) }
        let notSaved = SongLibrary(saved: false, add: "first", remove: "second")
        let saved = SongLibrary(saved: true, add: "first", remove: "second")
        // Today's toggle always starts at "Save to library", `isToggled` says it's saved
        let (off, on) = (#","isToggled":false"#, #","isToggled":true"#)
        #expect(try read("BOOKMARK_BORDER", off, true) == notSaved)
        #expect(try read("BOOKMARK_BORDER", on, true) == saved)
        #expect(try read("BOOKMARK_BORDER", "", false) == notSaved)
        // A default icon saying it's saved puts the removal first
        let savedFirst = SongLibrary(saved: true, add: "second", remove: "first")
        #expect(try read("BOOKMARK", "", false) == savedFirst)
        #expect(try read("BOOKMARK", on, false) == SongLibrary(saved: false, add: "second", remove: "first"))
        #expect(try read("LIBRARY_ADD", "", false) == notSaved)
        #expect(try read("LIBRARY_SAVED", "", true) == savedFirst)
        #expect(notSaved.toggle == "first" && saved.toggle == "second")
        #expect(try read("KEEP_OFF", "", false) == nil)
        #expect(SongLibrary(queue: try json("{}")) == nil)
    }
}
