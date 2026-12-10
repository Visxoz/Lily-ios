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
