import Foundation
import Testing
@testable import YTMCore

@Suite struct VisitorHarvestTests {
    private actor Issuer {
        private(set) var fetches = 0

        func issue() -> String {
            fetches += 1
            return "v\(fetches)"
        }
    }

    private struct Saved: Codable, Sendable {
        let value: String
        let fetched: Date
    }

    @Test func cachedValueSkipsNetworkAndAdoptsHarvestedID() async throws {
        let issuer = Issuer()
        let store = FileStore(directory: .temporaryDirectory.appending(path: "ytm-harvest-\(UUID().uuidString)"))
        let visitor = VisitorData(store: store) { await issuer.issue() }
        #expect(await visitor.cachedValue() == nil)
        #expect(await issuer.fetches == 0, "browse never triggers visitor_id")

        await visitor.adoptIfMissing(nil)
        await visitor.adoptIfMissing("bad\r\nheader")
        #expect(await visitor.cachedValue() == nil)

        await visitor.adoptIfMissing("harvested_1")
        #expect(await visitor.cachedValue() == "harvested_1")
        #expect(try await visitor.value() == "harvested_1")
        #expect(await issuer.fetches == 0)

        await visitor.adoptIfMissing("harvested_2")
        #expect(await visitor.cachedValue() == "harvested_1", "keeps the first valid ID")
    }

    @Test func forgetDropsStaleHarvestFromEarlierGeneration() async {
        let issuer = Issuer()
        let store = FileStore(directory: .temporaryDirectory.appending(path: "ytm-harvest-gen-\(UUID().uuidString)"))
        let visitor = VisitorData(store: store) { await issuer.issue() }
        let before = await visitor.cached()
        #expect(before.value == nil)
        await visitor.forget()
        await visitor.adoptIfMissing("stale_id", generation: before.generation)
        #expect(await visitor.cachedValue() == nil)
    }

    @Test(.timeLimit(.minutes(1))) func cachedValueRefreshesStaleIDInBackground() async {
        let issuer = Issuer()
        let store = FileStore(directory: .temporaryDirectory.appending(path: "ytm-harvest-stale-\(UUID().uuidString)"))
        store.save(Saved(value: "old", fetched: .now.addingTimeInterval(-2 * 86_400)), to: .visitor)
        let visitor = VisitorData(store: store) { await issuer.issue() }
        var value = await visitor.cachedValue()
        #expect(value == "old")
        while value == "old" {
            await Task.yield()
            value = await visitor.cachedValue()
        }
        #expect(value == "v1")
        #expect(await issuer.fetches == 1)
    }

    @Test(.timeLimit(.minutes(1))) func forgetCancelsStaleRefreshAndNeverRepopulates() async {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ytm-harvest-forget-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileStore(directory: dir)
        store.save(Saved(value: "old", fetched: .now.addingTimeInterval(-2 * 86_400)), to: .visitor)
        let (started, didStart) = AsyncStream.makeStream(of: Void.self)
        let (cancelled, didCancel) = AsyncStream.makeStream(of: Void.self)
        let visitor = VisitorData(store: store) {
            didStart.yield()
            await withTaskCancellationHandler {
                try? await Task.sleep(for: .seconds(10))
            } onCancel: {
                didCancel.yield()
            }
            return "stale_refresh"
        }
        #expect(await visitor.cachedValue() == "old")
        for await _ in started { break }
        await visitor.forget()
        for await _ in cancelled { break }
        // Give the cancelled refresh a moment to unwind without repopulating
        try? await Task.sleep(for: .milliseconds(20))
        #expect(await visitor.cachedValue() == nil)
        #expect(store.load(Saved.self, from: .visitor) == nil)

        // Rapid forget right after cachedValue never lets a queued refresh repopulate
        for run in 0..<20 {
            let runDir = FileManager.default.temporaryDirectory.appending(path: "ytm-harvest-race-\(run)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: runDir) }
            let runStore = FileStore(directory: runDir)
            runStore.save(Saved(value: "old", fetched: .now.addingTimeInterval(-2 * 86_400)), to: .visitor)
            let issuer = Issuer()
            let raced = VisitorData(store: runStore) { await issuer.issue() }
            #expect(await raced.cachedValue() == "old")
            await raced.forget()
            for _ in 0..<5 { await Task.yield() }
            #expect(await raced.cachedValue() == nil)
            #expect(runStore.load(Saved.self, from: .visitor) == nil)
        }
    }

    @Test func fieldMasksKeepRequiredPathsAndRespectSchema() {
        let browse = FieldMasks.browse(authenticated: true)
        #expect(browse.contains("responseContext(visitorData,serviceTrackingParams)"))
        #expect(browse.contains("sectionListContinuation"))
        // Keep buttons and continuation items out of plain music shelves
        let shelfRange = browse.range(of: "musicShelfRenderer(")
        let gridRange = browse.range(of: "gridRenderer(")
        if let shelfStart = shelfRange?.lowerBound, let gridStart = gridRange?.lowerBound {
            let shelfSlice = browse[shelfStart..<gridStart]
            #expect(!shelfSlice.contains("musicNavigationButtonRenderer"))
            #expect(!shelfSlice.contains("continuationItemRenderer"))
        } else {
            Issue.record("expected musicShelfRenderer and gridRenderer in browse mask")
        }
        let playlistTracks = FieldMasks.playlistTracks(authenticated: true)
        #expect(playlistTracks.contains("musicPlaylistShelfRenderer"))
        #expect(playlistTracks.contains("continuationItemRenderer.continuationEndpoint"))
        #expect(playlistTracks.contains("appendContinuationItemsAction.continuationItems"))
        #expect(FieldMasks.rating.contains("playerOverlays.playerOverlayRenderer.actions.likeButtonRenderer.likeStatus"))
        #expect(FieldMasks.rating.contains("responseContext.serviceTrackingParams"))
        #expect(FieldMasks.rating.contains("watchNextTabbedResultsRenderer.tabs.tabRenderer.endpoint.browseEndpoint"))
        let radio = FieldMasks.radio(authenticated: true)
        #expect(radio.contains("responseContext(visitorData,serviceTrackingParams)"))
        #expect(radio.contains("playlistPanelVideoWrapperRenderer.primaryRenderer.playlistPanelVideoRenderer"))
    }

    @Test func apiSessionKeepsNoCacheOrCookies() {
        let config = HTTP.api.configuration
        #expect(config.urlCache == nil)
        #expect(config.requestCachePolicy == .reloadIgnoringLocalCacheData)
        #expect(config.httpCookieStorage == nil)
        #expect(!config.httpShouldSetCookies)
        #expect(config.httpCookieAcceptPolicy == .never)
    }
}
