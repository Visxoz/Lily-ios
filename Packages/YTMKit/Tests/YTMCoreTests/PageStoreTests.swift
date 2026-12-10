import Foundation
import Testing
@testable import YTMCore

@Suite final class PageStoreTests: Sendable {
    private let directory = URL.temporaryDirectory.appending(path: "ytm-pages-\(UUID().uuidString)", directoryHint: .isDirectory)

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private func page(_ title: String, editable: Bool = true, more: Continuation? = nil) -> Page {
        var track = Track(id: "abcdefghijk", title: "Song")
        track.setVideoId = "entry"
        var header = PageHeader(label: "Playlist", title: title, playlistId: "PL1")
        header.editable = editable
        header.saved = false
        return Page(header: header, sections: [.tracks(TrackSection(title: "", tracks: [track], mode: .section))], more: more)
    }

    @Test func keepsWholePagesWithoutTheirEntryIDsOrEditing() async throws {
        let store = PageStore(directory: directory)
        store.save(page("Mine"), for: .playlist("PL1"))
        let saved = try #require(await store.loadTimed(.playlist("PL1"))?.page)
        #expect(page("Mine").kept == saved, "so a fresh copy can be checked against it")
        #expect(saved.header?.title == "Mine" && saved.header?.playlistId == "PL1")
        #expect(saved.header?.editable == nil, "rows without entry IDs can't be edited")
        #expect(saved.header?.saved == nil, "an own playlist offers no Save to library")
        store.save(page("Theirs", editable: false), for: .playlist("PL2"))
        #expect(await store.loadTimed(.playlist("PL2"))?.page.header?.saved == false)
        store.remove(.playlist("PL2"))
        #expect(saved.headerTracks.map(\.id) == ["abcdefghijk"] && saved.headerTracks.first?.setVideoId == nil)
        store.save(page("Part", more: .tracks(token: "t")), for: .playlist("PL1"))
        #expect(await store.loadTimed(.playlist("PL1"))?.page.header?.title == "Mine", "a first batch never replaces the whole")
        store.save(page("Other"), for: .home)
        store.save(page("Odd"), for: .album("../x"))
        #expect(store.url(.home) == nil && store.url(.album("../x")) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)) == ["playlist-PL1.json"])
    }

    @Test func dropsThePagesOpenedLongestAgoPastTheLimit() async throws {
        let store = PageStore(directory: directory, limit: 2)
        store.save(page("A"), for: .album("a"))
        store.save(page("B"), for: .artist("b"))
        // Waits out queued saves so they can't overwrite the hand-set dates
        #expect(await store.loadTimed(.artist("b")) != nil)
        // A saved first, so only being opened since keeps it
        for (age, route) in [(0.0, Route.album("a")), (1.0, Route.artist("b"))] {
            let path = try #require(store.url(route)).path(percentEncoded: false)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: age)], ofItemAtPath: path)
        }
        #expect(await store.loadTimed(.album("a")) != nil)
        store.save(page("C"), for: .playlist("c"))
        #expect(await store.loadTimed(.artist("b")) == nil)
        #expect(await store.loadTimed(.album("a")) != nil)
        #expect(await store.loadTimed(.playlist("c")) != nil)
    }

    @Test func removesOneOrAll() async {
        let store = PageStore(directory: directory)
        store.save(page("A"), for: .album("a"))
        store.save(page("B"), for: .album("b"))
        store.remove(.album("a"))
        #expect(await store.loadTimed(.album("a")) == nil)
        #expect(await store.loadTimed(.album("b")) != nil)
        store.removeAll()
        store.save(page("C"), for: .album("c"))
        #expect(await store.loadTimed(.album("b")) == nil)
        #expect(await store.loadTimed(.album("c"))?.page.header?.title == "C", "a save after clearing lands")
    }
}
