import Foundation
import Testing
@testable import YTMCore

@Suite(.serialized) struct PageBenchmarks {
    @Test func editingAndReopeningAPlaylist() async throws {
        let directory = URL.temporaryDirectory.appending(path: "ytm-bench-pages-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PageStore(directory: directory)
        let route = Route.playlist("PLbench")
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var tracks = BenchFixtures.tracks(count: CoreBench.full ? 5_000 : 100)
        for i in tracks.indices { tracks[i].setVideoId = "entry\(i)" }
        var header = PageHeader(title: "Playlist")
        header.editable = true
        let page = Page(header: header, sections: [.tracks(.init(title: "", tracks: tracks, mode: .section))])

        // A burst measures the caller's work, the next measurement includes encoding and atomic replacement
        CoreBench.run("playlist_submit_5000", batch: 10) {
            store.save(page, for: route, fetchedAt: date)
            return UInt64(tracks.count)
        }
        _ = await store.bytes()
        await CoreBench.runAsync("playlist_save_and_drain_5000", samples: 9) {
            store.save(page, for: route, fetchedAt: date)
            return await store.bytes() > 0 ? 1 : 0
        }
        let reads = await CoreBench.runAsync("playlist_reopen_5000", samples: 9) {
            UInt64(await store.loadTimed(route)?.page.headerTracks.count ?? 0)
        }
        #expect(reads.digest > 0)
        let saved = try #require(await store.loadTimed(route))
        #expect(saved.page == page.kept && saved.fetchedAt == date)
        if CoreBench.full {
            let url = try #require(store.url(route))
            let bytes = try Data(contentsOf: url).count
            print("[SIZE] playlist_5000 | file=\(bytes) | allocated=\(await store.bytes())")
        }
    }

    @Test func typingInALoadedPlaylist() async throws {
        let sections = BenchFixtures.mixedScriptSections(count: CoreBench.full ? 5_000 : 100)
        let search = RowSearch()
        let queries = try ["z", "ze", "zem", "zemf", "zemfi", "zemfir", "zemfira"].map {
            try #require(RowQuery($0))
        }
        let report = await CoreBench.runAsync("rowsearch_typing_5000", unit: "sequence") {
            var count = 0
            for query in queries {
                count += await search.matches(query, in: sections)?.rows(0, in: sections).count ?? 0
            }
            return UInt64(count)
        }
        #expect(report.digest > 0)
    }
}
