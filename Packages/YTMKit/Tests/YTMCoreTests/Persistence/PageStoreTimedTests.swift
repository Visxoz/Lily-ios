import Foundation
import Testing
@testable import YTMCore

@Suite final class PageStoreTimedTests: Sendable {
    private let directory = URL.temporaryDirectory.appending(path: "ytm-pages-timed-\(UUID().uuidString)", directoryHint: .isDirectory)

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private func samplePage(_ title: String) -> Page {
        Page(
            header: PageHeader(title: title),
            sections: [.cards(CardSection(title: "Row", cards: [Card(kind: .album, id: "MPREb1", title: "RAM")], layout: .carousel))]
        )
    }

    @Test func savesAndLoadsEnvelopeWithFetchedTimestamp() async throws {
        let store = PageStore(directory: directory)
        let savedAt = Date(timeIntervalSince1970: 1_780_000_000)
        store.save(samplePage("Discovery"), for: .album("MPREb1"), fetchedAt: savedAt)

        let loaded = try #require(await store.loadTimed(.album("MPREb1")))
        #expect(loaded.page.header?.title == "Discovery")
        #expect(loaded.fetchedAt == savedAt)
    }

    @Test func aCancelledReadLeavesTheSavedPageAlone() async {
        let store = PageStore(directory: directory)
        let route = Route.album("MPREb1")
        let page = samplePage("Discovery")
        store.save(page, for: route)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await store.loadTimed(route)
        }
        #expect(await cancelled.value == nil)
        #expect(await store.loadTimed(route)?.page == page)
    }

    @Test func publicHomeKeepsItsOwnAgeAndLocaleAndNeverReadsAPersonalFeed() async throws {
        let store = PageStore(directory: directory)
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let locale = ContentLocale(language: "en", region: "GB")
        let page = samplePage("Charts")
        store.save(samplePage("My feed"), for: .home)
        #expect(!store.keeps(.home))
        #expect(await store.publicHome(for: locale, maxAge: 60, now: now) == nil)
        store.savePublicHome(page, for: locale, fetchedAt: now)
        var part = samplePage("Part")
        part.more = .tracks(token: "next")
        store.savePublicHome(part, for: locale, fetchedAt: now)
        #expect(await store.loadTimed(.home) == nil)
        #expect(await store.publicHome(for: locale, maxAge: 60, now: now)?.page == page)
        #expect(await store.publicHome(for: locale, maxAge: 60, now: now.addingTimeInterval(60)) == nil)
        #expect(await store.publicHome(for: locale, maxAge: 60, now: now.addingTimeInterval(-1)) == nil)
        #expect(await store.publicHome(for: ContentLocale(language: "fr", region: "GB"), maxAge: 60, now: now) == nil)
    }

    @Test func decodesLegacyBarePageWithDistantPastTimestamp() async throws {
        let store = PageStore(directory: directory)
        let route = Route.playlist("PLlegacy")
        let url = try #require(store.url(route))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(samplePage("Legacy").kept).write(to: url, options: .atomic)

        let loaded = try #require(await store.loadTimed(route))
        #expect(loaded.page.header?.title == "Legacy")
        #expect(loaded.fetchedAt == .distantPast)
    }

    @Test func largePlaylistKeepsTimestampAndDropsAllPrivateFields() async throws {
        let store = PageStore(directory: directory)
        let route = Route.playlist("PLlarge")
        let url = try #require(store.url(route))
        let savedAt = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let tracks = (0..<500).map { i in
            var track = Track(id: "song\(i)", title: "Music \(i)", artists: [.init(id: "abc", name: "Artist")])
            track.setVideoId = "private-entry-\(i)"
            track.historyToken = "private-history-\(i)"
            track.uploadEntity = "private-upload-\(i)"
            return track
        }
        var page = Page(header: PageHeader(title: "Songs"), sections: [.tracks(.init(title: "", tracks: tracks, mode: .section))])
        page.header?.editable = true
        page.header?.saved = true
        store.save(page, for: route, fetchedAt: savedAt)
        let loaded = try #require(await store.loadTimed(route))
        #expect(loaded.fetchedAt == savedAt)
        #expect(loaded.page == page.kept)
        #expect(page.headerTracks.first?.historyToken != nil)
        let packed = try Data(contentsOf: url)
        let json = try #require(PageData.unpack(packed))
        #expect(packed.count < json.count / 2)
        #expect(json.range(of: Data("private-".utf8)) == nil)

        try packed.prefix(packed.count / 2).write(to: url, options: .atomic)
        #expect(await store.loadTimed(route) == nil)
        store.save(samplePage("Fresh"), for: route)
        #expect(await store.loadTimed(route)?.page.header?.title == "Fresh")
    }

    @Test func unpackRejectsBadSizesAndTruncatedHeaders() throws {
        let plain = Data("{}".utf8)
        #expect(PageData.pack(plain) == plain)
        #expect(PageData.unpack(plain) == plain)
        let json = Data(repeating: 65, count: 20_000)
        let packed = PageData.pack(json)
        #expect(packed.count < json.count)
        #expect(PageData.unpack(packed) == json)
        #expect(PageData.unpack(packed.prefix(6)) == nil)
        for declared: UInt32 in [0, 19_999, 20_001, .max] {
            var damaged = packed
            damaged.withUnsafeMutableBytes { $0.storeBytes(of: declared.littleEndian, toByteOffset: 4, as: UInt32.self) }
            #expect(PageData.unpack(damaged) == nil)
        }
    }

    @Test func persistsExpandedExploreAndLibraryRoutesSafely() async throws {
        let store = PageStore(directory: directory)
        let routes: [Route] = [
            .explore, .charts, .newReleases, .moodsAndGenres,
            .genre("ggMPOg1uX1JOQW/../unsafe?x=1"),
            .libraryPlaylists, .libraryAlbums, .libraryArtists, .librarySongs, .libraryPodcasts,
        ]
        for (index, route) in routes.enumerated() {
            #expect(store.keeps(route), "expected \(route) to be persisted")
            let url = try #require(store.url(route))
            #expect(url.deletingLastPathComponent() == directory, "file stays inside pages directory")
            let timestamp = Date(timeIntervalSince1970: 1_780_000_000 + Double(index))
            store.save(samplePage("Page \(index)"), for: route, fetchedAt: timestamp)
        }
        for (index, route) in routes.enumerated() {
            let loaded = try #require(await store.loadTimed(route))
            #expect(loaded.page.header?.title == "Page \(index)")
            #expect(loaded.fetchedAt == Date(timeIntervalSince1970: 1_780_000_000 + Double(index)))
        }

        // Unpersisted and malformed routes still return nil
        for skipped in [Route.home, .library, .history, .search("daft punk"), .genre(""), .album("../escape")] {
            #expect(!store.keeps(skipped) && store.url(skipped) == nil)
        }
    }
}
