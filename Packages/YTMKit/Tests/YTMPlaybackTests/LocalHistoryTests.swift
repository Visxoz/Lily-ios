import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

struct LocalHistoryTests {
    @Test(arguments: [StoreFile.history, .recentHistory])
    func playsDuringALockedLaunchMergeOnUnlock(_ locked: StoreFile) async throws {
        let folder = URL.temporaryDirectory.appending(path: "history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FileStore(directory: folder)
        var saved = PlayHistory(tracks: songs("a"))
        store.saveHistory(saved)
        #expect(store.exists(.history))
        saved.record(song("b"))
        store.saveHistory(saved)
        #expect(store.exists(.recentHistory))

        let path = folder.appending(path: locked.rawValue + ".json").path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        let history = await LocalHistory(store: store)
        await history.load()
        await history.record(song("c"))
        await history.saveNow()
        await history.load()
        let loadedWhileLocked = await history.isLoaded
        #expect(!loadedWhileLocked)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        await history.load()
        let resumed = await history.history
        #expect(resumed.tracks.map(\.id) == ["c", "b", "a"])
        #expect(resumed.skipped == ["b", "c"])
        let restored = try #require(store.load(PlayHistory.self, from: .history))
        #expect(restored.tracks == resumed.tracks)
        #expect(restored.skipped == resumed.skipped)
    }

    @Test func searchesBeforeTheReadGoOnTopOfTheFile() async {
        let folder = URL.temporaryDirectory.appending(path: "searches-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FileStore(directory: folder)
        var saved = RecentSearches(queries: ["old"])
        saved.recordPlay(song("a"))
        store.save(saved, to: .searches)

        let history = await LocalHistory(store: store)
        await history.recordSearch("new")
        await history.recordSearchPlay(song("b"))
        await history.load()
        let merged = await history.searches
        #expect(merged.queries == ["new", "old"])
        #expect(merged.played.map(\.id) == ["b", "a"])
        let kept = store.load(RecentSearches.self, from: .searches)
        #expect(kept?.queries == merged.queries && kept?.played == merged.played)
    }
}
