import Foundation
import Observation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct SettingsStoreTests {
    @Test func anUndecodableFileIsSetAsideForTheDefaults() async throws {
        let directory = URL.temporaryDirectory.appending(path: "ytm-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: directory.appending(path: "settings.json"))
        let store = FileStore(directory: directory)
        let settings = SettingsStore(store: store)
        await settings.load()
        #expect(settings.isLoaded)
        #expect(settings.value == Settings())
        #expect(store.isSetAside(.settings))
    }

    @Test func aLockedFileIsReadAgainAndNeverSavedOver() async throws {
        var saved = Settings()
        saved.resumeOnOpen = true
        let (store, unlock) = try lockedStore(saved, in: .settings)
        let settings = SettingsStore(store: store)
        await settings.load()
        #expect(!settings.isLoaded, "still locked")
        // Would be saved over it were the store loaded
        settings.value.pauseAtZeroVolume = true
        settings.saveNow()
        try unlock()
        #expect(store.load(Settings.self, from: .settings) == saved, "nothing saved over it while locked")
        await settings.load()
        #expect(settings.isLoaded)
        #expect(settings.value == saved)
    }

    @Test func stripedObservationIsolatesUnrelatedIDsAndNotifiesMatchingAndAll() {
        let striped = StripedObservation()
        let fired = ObservedChange()
        withObservationTracking {
            striped.observe("target-song-id")
        } onChange: {
            fired.mark()
        }
        striped.notify("target-song-id")
        #expect(fired.happened)

        let batchFired = ObservedChange()
        withObservationTracking {
            striped.observe("batch-song-id")
        } onChange: {
            batchFired.mark()
        }
        striped.notify(["other-1", "batch-song-id", "batch-song-id"])
        #expect(batchFired.happened)

        let allFired = ObservedChange()
        withObservationTracking {
            striped.observe("any-song-id")
        } onChange: {
            allFired.mark()
        }
        striped.notifyAll()
        #expect(allFired.happened)
    }
}
