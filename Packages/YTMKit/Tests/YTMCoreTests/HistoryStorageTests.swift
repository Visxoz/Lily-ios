import Foundation
import Testing
@testable import YTMCore

struct HistoryStorageTests {
    private func withStore(_ run: (FileStore, URL) throws -> Void) throws {
        let folder = URL.temporaryDirectory.appending(path: "history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try run(FileStore(directory: folder), folder)
    }

    private func check(_ expected: PlayHistory, _ store: FileStore) throws {
        let saved = try #require(store.load(PlayHistory.self, from: .history))
        #expect(saved.tracks == expected.tracks)
        #expect(saved.skipped == expected.skipped.intersection(expected.tracks.map(\.id)))
    }

    @Test func playsAndRepeatsSurviveRelaunchAndTheHistoryLimit() throws {
        try withStore { store, folder in
            var history = PlayHistory(tracks: (0..<500).map { Track(id: String($0), title: "Original") })
            store.save(history, to: .history)
            try check(history, store)
            for i in 0..<53 {
                let id = String(i.isMultiple(of: 3) ? 12 : 480 + i)
                history.record(Track(id: id, title: "Take \(i)"))
                store.saveHistory(history)
                if i == 0 || i == 24 { try check(history, store) }
                if !i.isMultiple(of: 4) { history.markHeard(id) }
                store.saveHistory(history)
                if [0, 1, 12, 23, 24, 25, 47, 48, 52].contains(i) {
                    try check(history, store)
                    try check(history, FileStore(directory: folder))
                }
            }
            let recent = try #require(store.load(PlayHistory.Saved.self, from: .recentHistory))
            #expect(recent.tracks.count < 24)
        }
    }

    @Test func aLateCopyOfRecentPlaysCannotBringBackARemovedSong() throws {
        try withStore { store, folder in
            var history = PlayHistory(tracks: [Track(id: "a", title: "A")])
            store.saveHistory(history)
            try check(history, store)
            history.record(Track(id: "b", title: "B"))
            store.saveHistory(history)
            try check(history, store)
            let recent = try #require(store.load(PlayHistory.Saved.self, from: .recentHistory))
            let taken = history.remove("b")
            let removed = try #require(taken)
            store.saveHistory(history)
            try check(history, store)
            #expect(!store.exists(.recentHistory))
            // Simulate a quit between replacing the whole file and removing the previous batch.
            store.save(recent, to: .recentHistory)
            try check(history, store)
            history.markHeard("b")
            history.putBack(removed.track, at: removed.at)
            store.saveHistory(history)
            try check(history, store)
            history.record(Track(id: "a", title: "A again"))
            store.saveHistory(history)
            try check(history, store)
            store.remove(.history)
            #expect(!store.exists(.history) && !store.exists(.recentHistory))
            #expect(FileStore(directory: folder).load(PlayHistory.self, from: .history) == nil)
        }
    }

    @Test func aFailedFullSaveDoesntDivertTheNextPlayToAnOrphanFile() throws {
        try withStore { store, folder in
            var history = PlayHistory(tracks: [Track(id: "a", title: "A")])
            try Data().write(to: folder)
            store.saveHistory(history)
            #expect(store.load(PlayHistory.self, from: .history) == nil)
            try FileManager.default.removeItem(at: folder)
            history.record(Track(id: "b", title: "B"))
            store.saveHistory(history)
            try check(history, store)
            #expect(!store.exists(.recentHistory))
        }
    }

    @Test func aFailedRecentSaveFallsBackToTheWholeHistory() throws {
        try withStore { store, folder in
            var history = PlayHistory(tracks: [Track(id: "a", title: "A")])
            store.saveHistory(history)
            try check(history, store)
            let blocked = folder.appending(path: StoreFile.recentHistory.rawValue + ".json")
            try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
            history.record(Track(id: "b", title: "B"))
            store.saveHistory(history)
            try check(history, store)
            try FileManager.default.removeItem(at: blocked)
            history.markHeard("b")
            store.saveHistory(history)
            try check(history, store)
            try check(history, FileStore(directory: folder))
        }
    }

    @Test func aDamagedRecentListCannotMarkSkippedSongsHeard() throws {
        try withStore { store, folder in
            let original = PlayHistory(tracks: [Track(id: "a", title: "A")], skipped: ["a"])
            store.saveHistory(original)
            try check(original, store)
            let recent = folder.appending(path: StoreFile.recentHistory.rawValue + ".json")
            let damaged = #"{"batch":"\#(original.batch)","tracks":[]}"#
            try Data(damaged.utf8).write(to: recent)
            try check(original, store)
        }
    }

    @Test func anUnreadableHistoryIsSetAsideRatherThanSavedOver() throws {
        try withStore { store, folder in
            let damaged = Data("not json".utf8)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try damaged.write(to: folder.appending(path: StoreFile.history.rawValue + ".json"))
            #expect(store.load(PlayHistory.self, from: .history) == nil)
            let history = PlayHistory(tracks: [Track(id: "a", title: "A")])
            store.saveHistory(history)
            try check(history, store)
            #expect(store.isSetAside(.history))
            let aside = try Data(contentsOf: folder.appending(path: StoreFile.history.rawValue + ".json.unreadable"))
            #expect(aside == damaged)
        }
    }
}
