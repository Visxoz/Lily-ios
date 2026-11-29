import Foundation
import Testing
@testable import YTMCore

@Suite struct PageStoreTests {
    private let directory = URL.temporaryDirectory.appending(path: "ytm-pages-\(UUID().uuidString)", directoryHint: .isDirectory)

    private func page(_ title: String, editable: Bool = true, more: Continuation? = nil) -> Page {
        var track = Track(id: "abcdefghijk", title: "Song")
        track.setVideoId = "entry"
        var header = PageHeader(label: "Playlist", title: title, playlistId: "PL1")
        header.editable = editable
        header.saved = false
        return Page(header: header, sections: [.tracks(TrackSection(title: "", tracks: [track], mode: .section))], more: more)
    }

    @Test func keepsWholePagesWithoutTheirEntryIDsOrEditing() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PageStore(directory: directory)
        store.save(page("Mine"), for: .playlist("PL1"))
        let saved = try #require(await store.load(.playlist("PL1")))
        #expect(saved.header?.title == "Mine" && saved.header?.playlistId == "PL1")
        #expect(saved.header?.editable == nil, "rows without entry IDs can't be edited")
        #expect(saved.header?.saved == nil, "an own playlist offers no Save to library")
        store.save(page("Theirs", editable: false), for: .playlist("PL2"))
        #expect(await store.load(.playlist("PL2"))?.header?.saved == false)
        store.remove(.playlist("PL2"))
        #expect(saved.headerTracks.map(\.id) == ["abcdefghijk"] && saved.headerTracks.first?.setVideoId == nil)
        store.save(page("Part", more: .tracks(token: "t")), for: .playlist("PL1"))
        #expect(await store.load(.playlist("PL1"))?.header?.title == "Mine", "a first batch never replaces the whole")
        store.save(page("Other"), for: .home)
        store.save(page("Odd"), for: .album("../x"))
        #expect(store.url(.home) == nil && store.url(.album("../x")) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)) == ["playlist-PL1.json"])
    }

    @Test func dropsThePagesOpenedLongestAgoPastTheLimit() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PageStore(directory: directory, limit: 2)
        store.save(page("A"), for: .album("a"))
        store.save(page("B"), for: .artist("b"))
        // Waits out the queued saves, which would otherwise set the dates after the hand-set ones
        #expect(await store.load(.artist("b")) != nil)
        // A saved first, so only being opened since keeps it
        for (age, route) in [(0.0, Route.album("a")), (1.0, Route.artist("b"))] {
            let path = try #require(store.url(route)).path(percentEncoded: false)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: age)], ofItemAtPath: path)
        }
        #expect(await store.load(.album("a")) != nil)
        store.save(page("C"), for: .playlist("c"))
        #expect(await store.load(.artist("b")) == nil)
        #expect(await store.load(.album("a")) != nil)
        #expect(await store.load(.playlist("c")) != nil)
    }

    @Test func removesOneOrAll() async {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PageStore(directory: directory)
        store.save(page("A"), for: .album("a"))
        store.save(page("B"), for: .album("b"))
        store.remove(.album("a"))
        #expect(await store.load(.album("a")) == nil)
        #expect(await store.load(.album("b")) != nil)
        store.removeAll()
        store.save(page("C"), for: .album("c"))
        #expect(await store.load(.album("b")) == nil)
        #expect(await store.load(.album("c"))?.header?.title == "C", "a save after clearing lands")
    }
}
