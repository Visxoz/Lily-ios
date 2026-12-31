import Foundation
import Testing
@testable import YTMCore

@Suite struct LocalLibraryTests {
    private let songs = ["a", "b", "c"].map { Track(id: $0, title: $0) }

    @Test func holdsEachSongOnce() throws {
        var library = LocalLibrary()
        let untitled = library.create("  ", with: songs)
        #expect(untitled == nil, "no empty title")
        let created = library.create(" Mix ", with: songs + songs.prefix(1))
        let id = try #require(created)
        library.add([songs[2], Track(id: "d", title: "d")], to: id)
        #expect(library.playlist(id)?.title == "Mix")
        #expect(library.playlist(id)?.tracks.map(\.id) == ["a", "b", "c", "d"])
        #expect(library.options(adding: ["a", "d"]).first?.contains == true)
        #expect(library.options(adding: ["a", "e"]).first?.contains == false)
        library.remove([songs[0], songs[2]], from: id)
        #expect(library.playlist(id)?.tracks.map(\.id) == ["b", "d"])
    }

    @Test func movesASongToWhereItIsDropped() throws {
        var library = LocalLibrary()
        let created = library.create("Mix", with: songs)
        let id = try #require(created)
        for (song, target, order) in [("a", 1, ["b", "a", "c"]), ("c", 0, ["c", "b", "a"]), ("c", 9, ["c", "b", "a"]), ("x", 0, ["c", "b", "a"])] {
            library.move(song, to: target, in: id)
            #expect(library.playlist(id)?.tracks.map(\.id) == order)
        }
    }

    @Test func savingTwiceTakesItOut() {
        var library = LocalLibrary()
        let album = Card(kind: .album, id: "MPREb_x", title: "X")
        let saved = library.toggleSaved(album)
        #expect(saved)
        #expect(library.isSaved(album))
        let unsaved = library.toggleSaved(album)
        #expect(!unsaved)
        #expect(library.saved.isEmpty)
    }

    @Test func anUnreadableSongLosesOnlyItself() throws {
        let id = UUID()
        let json = #"{"playlists": [{"id": "\#(id.uuidString)", "title": "Mix", "tracks": [{"id": "a", "title": "a", "artists": [], "isVideo": false}, {"title": 1}]}, {"title": "no id"}], "saved": [{"kind": "album", "id": "MPREb_x", "title": "X", "subtitle": ""}, {"kind": "planet"}]}"#
        let library = try JSONDecoder().decode(LocalLibrary.self, from: Data(json.utf8))
        #expect(library.playlists.map(\.id) == [id])
        #expect(library.playlist(id)?.tracks.map(\.id) == ["a"])
        #expect(library.saved.map(\.id) == ["MPREb_x"])
        let empty = try JSONDecoder().decode(LocalLibrary.self, from: Data("{}".utf8))
        #expect(empty == LocalLibrary())
    }
}
