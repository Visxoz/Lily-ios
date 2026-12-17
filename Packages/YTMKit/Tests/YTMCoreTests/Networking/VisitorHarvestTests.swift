import Foundation
import Synchronization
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

    @Test(.timeLimit(.minutes(1))) func visitorFallbackReadsSplitFieldsAndStopsAtTheEndOfTheHead() async throws {
        let (chunks, send) = AsyncStream.makeStream(of: Data.self)
        send.yield(Data(#"{"visitorDa"#.utf8))
        send.yield(Data(#"ta":"guest%3D","INNERTUBE_CL"#.utf8))
        send.yield(Data(#"IENT_VERSION":"1.20260301.00.00"}"#.utf8))
        // Leave the body open while the two fields are enough
        let details = try await VisitorData.pageDetails(in: chunks)
        send.finish()
        #expect(details.visitor == "guest%3D")
        #expect(details.version == "1.20260301.00.00")
    }

    @Test func visitorFallbackRejectsInvalidOrOversizedValuesAndKeepsAValidIdWithoutAVersion() async throws {
        for value in ["", "bad\r\nheader", String(repeating: "a", count: 4_097), "good_1"] {
            let (chunks, send) = AsyncStream.makeStream(of: Data.self)
            send.yield(Data(#"{"visitorData":"\#(value)"}"#.utf8))
            send.finish()
            let details = try await VisitorData.pageDetails(in: chunks)
            #expect(details.visitor == (value == "good_1" ? value : nil))
            #expect(details.version == nil)
        }
    }

    @Test func onlyBackgroundRefreshesAvoidExpensiveAndConstrainedLinks() throws {
        for allowed in [false, true] {
            let visitor = try VisitorData.visitorRequest(allowsConstrained: allowed)
            let fallback = try VisitorData.homePage(allowsConstrained: allowed)
            for request in [visitor, fallback] {
                #expect(request.allowsExpensiveNetworkAccess == allowed)
                #expect(request.allowsConstrainedNetworkAccess == allowed)
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func aFailedBackgroundRefreshDoesNotRetryWithEveryShelf() async throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileStore(directory: dir)
        store.save(Saved(value: "old", fetched: .now.addingTimeInterval(-2 * 86_400)), to: .visitor)
        let (attempts, started) = AsyncStream.makeStream(of: Bool.self)
        let visitor = VisitorData(store: store) { allowed in
            started.yield(allowed)
            if allowed { return "on_demand" }
            throw HTTP.surfaced(URLError(.notConnectedToInternet, userInfo: [
                NSURLErrorNetworkUnavailableReasonKey: URLError.NetworkUnavailableReason.expensive.rawValue,
            ]))
        }
        let start = ContinuousClock.now
        var iterator = attempts.makeAsyncIterator()
        #expect(await visitor.cached(now: start).value == "old")
        #expect(await iterator.next() == false)
        for _ in 0..<20 { #expect(await visitor.cached(now: start + .seconds(30)).value == "old") }
        #expect(try await visitor.candidate(replacing: "old") == "on_demand")
        #expect(await iterator.next() == true)
        #expect(await visitor.cached(now: start + .seconds(60)).value == "old")
        #expect(await iterator.next() == false)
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

    @Test(.timeLimit(.minutes(1))) func forgetLetsWaitersFinishAndNeverRepopulates() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ytm-harvest-forget-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileStore(directory: dir)
        let (started, didStart) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        let visitor = VisitorData(store: store) {
            didStart.yield()
            for await _ in released { break }
            return "old_account"
        }
        async let waiter = visitor.value()
        for await _ in started { break }
        await visitor.forget()
        release.yield()
        #expect(try await waiter == "old_account", "an account change never fails a request already waiting")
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

    @Test func coldFieldMaskCombinesVisitorDataCleanlyForSignedInAndSignedOut() {
        #expect(InnerTube.addingVisitorData(to: "contents.a") == "responseContext.visitorData,contents.a")
        #expect(
            InnerTube.addingVisitorData(to: "responseContext.serviceTrackingParams,contents.a")
                == "responseContext(visitorData,serviceTrackingParams),contents.a"
        )
        #expect(
            InnerTube.addingVisitorData(to: "responseContext.serviceTrackingParams")
                == "responseContext(visitorData,serviceTrackingParams)"
        )
        #expect(
            InnerTube.addingVisitorData(to: "a,responseContext.serviceTrackingParams,b")
                == "a,responseContext(visitorData,serviceTrackingParams),b"
        )
        #expect(
            InnerTube.addingVisitorData(to: "responseContext(visitorData,serviceTrackingParams),a")
                == "responseContext(visitorData,serviceTrackingParams),a"
        )
    }

    @Test func fieldMasksKeepRequiredPathsAndRespectSchema() {
        let browse = FieldMasks.browse(authenticated: true)
        #expect(browse.contains("responseContext.serviceTrackingParams"))
        #expect(!browse.contains("visitorData"))
        #expect(FieldMasks.homeContinuation.contains("sectionListContinuation"))
        // Keep buttons and continuation items out of plain music shelves
        let publicBrowse = FieldMasks.browse(authenticated: false)
        let shelfRange = publicBrowse.range(of: "musicShelfRenderer(")
        let gridRange = publicBrowse.range(of: "gridRenderer(")
        if let shelfStart = shelfRange?.lowerBound, let gridStart = gridRange?.lowerBound {
            let shelfSlice = publicBrowse[shelfStart..<gridStart]
            #expect(!shelfSlice.contains("musicNavigationButtonRenderer"))
            #expect(!shelfSlice.contains("continuationItemRenderer"))
        } else {
            Issue.record("expected musicShelfRenderer and gridRenderer in browse mask")
        }
        let playlistTracks = FieldMasks.playlistTracks(authenticated: true)
        #expect(playlistTracks.contains("musicPlaylistShelfRenderer"))
        #expect(playlistTracks.contains("continuationItemRenderer.continuationEndpoint"))
        for first in [playlistTracks, FieldMasks.videoIdsOnly(authenticated: true)] {
            #expect(first.contains("twoColumnBrowseResultsRenderer"))
            #expect(first.contains("singleColumnBrowseResultsRenderer"))
            #expect(!first.contains("appendContinuationItemsAction"))
            #expect(!first.contains("continuationContents"))
        }
        for more in [FieldMasks.playlistContinuation(authenticated: true), FieldMasks.videoIdsContinuation(authenticated: true)] {
            #expect(more.contains("appendContinuationItemsAction.continuationItems"))
            #expect(more.contains("musicPlaylistShelfContinuation"))
            #expect(more.contains("musicShelfContinuation"))
            #expect(!more.contains("BrowseResultsRenderer"))
        }
        #expect(FieldMasks.rating.contains("playerOverlays.playerOverlayRenderer.actions.likeButtonRenderer.likeStatus"))
        #expect(FieldMasks.rating.contains("responseContext.serviceTrackingParams"))
        #expect(FieldMasks.rating.contains("watchNextTabbedResultsRenderer.tabs.tabRenderer(unselectable,endpoint.browseEndpoint"))
        let radio = FieldMasks.radio(authenticated: true)
        #expect(radio.contains("responseContext.serviceTrackingParams"))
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

    @Test(.timeLimit(.minutes(1))) func cancellingVisitorWaitersResumesImmediatelyAndCancelsLastFetch() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ytm-visitor-cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileStore(directory: dir)
        let (started, didStart) = AsyncStream.makeStream(of: Int.self)
        let (releaseFirst, doReleaseFirst) = AsyncStream.makeStream(of: Void.self)
        let (secondCancelled, didCancelSecond) = AsyncStream.makeStream(of: Void.self)
        let attempts = Mutex(0)

        let visitor = VisitorData(store: store) { _ in
            let attempt = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            didStart.yield(attempt)
            if attempt == 1 {
                for await _ in releaseFirst { break }
                return "shared"
            }
            do {
                try await Task.sleep(for: .seconds(10))
                return "late"
            } catch {
                didCancelSecond.yield()
                throw error
            }
        }

        // Two callers share one fetch, cancelling the first resumes it while the second still completes
        var startIterator = started.makeAsyncIterator()
        let first = Task { try await visitor.value() }
        #expect(await startIterator.next() == 1)
        let second = Task { try await visitor.value() }
        try await Task.sleep(for: .milliseconds(20))
        first.cancel()
        await #expect(throws: CancellationError.self) { _ = try await first.value }
        doReleaseFirst.yield()
        #expect(try await second.value == "shared")

        // When the only waiter cancels, the underlying request is cancelled immediately
        await visitor.forget()
        let lone = Task { try await visitor.value() }
        #expect(await startIterator.next() == 2)
        lone.cancel()
        await #expect(throws: CancellationError.self) { _ = try await lone.value }
        for await _ in secondCancelled { break }
    }

    @Test(.timeLimit(.minutes(1))) func forgetCancelsBackgroundOnlyRefreshAndForegroundRetriesAfterConstrained() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ytm-visitor-bg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileStore(directory: dir)
        store.save(Saved(value: "old", fetched: .now.addingTimeInterval(-2 * 86_400)), to: .visitor)

        let (bgStarted, didStartBG) = AsyncStream.makeStream(of: Void.self)
        let (bgCancelled, didCancelBG) = AsyncStream.makeStream(of: Void.self)
        let visitor = VisitorData(store: store) { _ in
            didStartBG.yield()
            do {
                try await Task.sleep(for: .seconds(10))
                return "late"
            } catch {
                didCancelBG.yield()
                throw error
            }
        }
        #expect(await visitor.cachedValue() == "old")
        for await _ in bgStarted { break }
        await visitor.forget()
        for await _ in bgCancelled { break }

        // A foreground caller joining a background refresh that fails constrained retries with constrained links allowed
        let retryDir = FileManager.default.temporaryDirectory.appending(path: "ytm-visitor-retry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: retryDir) }
        let retryStore = FileStore(directory: retryDir)
        retryStore.save(Saved(value: "old", fetched: .now.addingTimeInterval(-2 * 86_400)), to: .visitor)
        let (refreshStarted, didStartRefresh) = AsyncStream.makeStream(of: Void.self)
        let (failRefresh, doFailRefresh) = AsyncStream.makeStream(of: Void.self)
        let modes = Mutex<[Bool]>([])
        let retrying = VisitorData(store: retryStore) { allowsConstrained in
            modes.withLock { $0.append(allowsConstrained) }
            if !allowsConstrained {
                didStartRefresh.yield()
                for await _ in failRefresh { break }
                throw HTTP.surfaced(URLError(.notConnectedToInternet, userInfo: [
                    NSURLErrorNetworkUnavailableReasonKey: URLError.NetworkUnavailableReason.constrained.rawValue,
                ]))
            }
            return "foreground_id"
        }
        #expect(await retrying.cachedValue() == "old")
        for await _ in refreshStarted { break }
        let foreground = Task { try await retrying.candidate(replacing: "old") }
        try await Task.sleep(for: .milliseconds(20))
        doFailRefresh.yield()
        #expect(try await foreground.value == "foreground_id")
        #expect(modes.withLock(\.self) == [false, true])
    }
}
