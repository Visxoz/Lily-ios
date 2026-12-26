import Foundation
import Testing
@testable import YTMCore

extension ImagePipelineTests {
    @Test(arguments: [ImagePipeline.smallEdge, ImagePipeline.cardEdge])
    func aRowTakesThePrefetchedBytesEvenWhenTheCacheCannotStoreThem(prefetchEdge: Int) async throws {
        let gate = ArtworkGate()
        defer { gate.open() }
        let pipeline = try gate.pipeline()
        let cover = "https://i.ytimg.com/vi/shared/hqdefault.jpg?version=1"
        let prefetch = Task { await pipeline.prefetch([cover], pixelEdge: prefetchEdge) }
        try await waitFor { await gate.firstPriority != nil }
        #expect(await gate.firstPriority == URLSessionTask.lowPriority)

        let row = Task { await pipeline.image(for: cover, pixelEdge: ImagePipeline.smallEdge) }
        try await waitFor { await pipeline.transfers.waiterCount == 2 }
        #expect(await gate.firstPriority == URLSessionTask.highPriority)
        prefetch.cancel()
        await prefetch.value
        #expect(await pipeline.transfers.waiterCount == 1)
        gate.open()

        #expect(await row.value?.width == ImagePipeline.smallEdge)
        #expect(await gate.requests.count == 1)
        #expect(await !gate.cancelled)
        await pipeline.prefetch([cover], pixelEdge: ImagePipeline.smallEdge)
        #expect(await gate.requests.count == 1, "the row is already in memory")
    }

    @Test(arguments: [false, true])
    func droppingTheLastArtworkWaiterStopsThePrefetch(attached: Bool) async throws {
        let gate = ArtworkGate()
        defer { gate.open() }
        let pipeline = try gate.pipeline()
        let cover = "https://lh3.googleusercontent.com/cancel=w120-h120"
        let prefetch = Task { await pipeline.prefetch([cover], pixelEdge: ImagePipeline.smallEdge) }
        try await waitFor { await gate.firstPriority != nil }
        let row = attached ? Task { await pipeline.image(for: cover, pixelEdge: ImagePipeline.smallEdge) } : nil
        if attached { try await waitFor { await pipeline.transfers.waiterCount == 2 } }

        prefetch.cancel()
        await prefetch.value
        if let row {
            #expect(await pipeline.transfers.waiterCount == 1)
            row.cancel()
            #expect(await row.value == nil)
        }
        try await waitFor { await gate.cancelled }
        #expect(await pipeline.transfers.waiterCount == 0)
        await pipeline.prefetch([cover], pixelEdge: ImagePipeline.smallEdge)
        #expect(await gate.requests.count == 2, "a cancelled transfer leaves no entry behind")
    }

    @Test func aFailedPrefetchLetsTheVisibleRequestTryOnItsOwnConnection() async throws {
        let gate = ArtworkGate(firstError: URLError(.timedOut))
        defer { gate.open() }
        let pipeline = try gate.pipeline()
        let cover = "https://lh3.googleusercontent.com/retry=w120-h120"
        let prefetch = Task { await pipeline.prefetch([cover], pixelEdge: ImagePipeline.smallEdge) }
        try await waitFor { await gate.firstPriority != nil }
        let row = Task { await pipeline.image(for: cover, pixelEdge: ImagePipeline.smallEdge) }
        try await waitFor { await pipeline.transfers.waiterCount == 2 }
        gate.open()

        await prefetch.value
        #expect(await row.value?.width == ImagePipeline.smallEdge)
        let requests = await gate.requests
        try #require(requests.count == 2)
        #expect(!requests[0].allowsConstrainedNetworkAccess)
        #expect(requests[0].timeoutInterval < requests[1].timeoutInterval)
        #expect(requests[1].allowsConstrainedNetworkAccess)
    }

    @Test(arguments: [false, true])
    func nowPlayingTakesOverTheNextCoverEvenWhenWiFiDrops(disconnected: Bool) async throws {
        let gate = ArtworkGate(firstError: disconnected ? URLError(.notConnectedToInternet) : nil)
        defer { gate.open() }
        let pipeline = try gate.pipeline()
        let cover = "https://lh3.googleusercontent.com/next=w120-h120"
        let upcoming = Task { await pipeline.prefetchPlayerArtwork(cover) }
        try await waitFor { await gate.firstPriority != nil }
        #expect(await gate.firstPriority == URLSessionTask.lowPriority)
        let playing = Task { await pipeline.image(for: cover, pixelEdge: ImagePipeline.playerEdge) }
        try await waitFor { await gate.firstPriority == URLSessionTask.highPriority }
        upcoming.cancel()
        await upcoming.value
        gate.open()

        let decoded = try #require(await playing.value)
        #expect(pipeline.cachedImage(for: cover, pixelEdge: ImagePipeline.playerEdge) === decoded)
        let requests = await gate.requests
        try #require(requests.count == (disconnected ? 2 : 1))
        #expect(!requests[0].allowsExpensiveNetworkAccess)
        #expect(!requests[0].allowsConstrainedNetworkAccess)
        if disconnected {
            #expect(requests[1].allowsExpensiveNetworkAccess)
            #expect(requests[1].allowsConstrainedNetworkAccess)
        }
    }

    @Test func aNextCoverNeverRetriesOnMobileByItself() async throws {
        let gate = ArtworkGate(firstError: URLError(.notConnectedToInternet))
        gate.open()
        let pipeline = try gate.pipeline()
        let cover = "https://lh3.googleusercontent.com/next=w544-h544"
        await pipeline.prefetchPlayerArtwork(cover)
        #expect(await gate.requests.count == 1)
        #expect(pipeline.cachedImage(for: cover, pixelEdge: ImagePipeline.playerEdge) == nil)
        await pipeline.prefetchPlayerArtwork(cover)
        #expect(pipeline.cachedImage(for: cover, pixelEdge: ImagePipeline.playerEdge) != nil)
        #expect(await gate.requests.count == 2)
    }

    @Test(arguments: [false, true])
    func aSaveCanTakePrefetchedBytesButRetriesAMiss(missing: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = ArtworkGate(firstError: missing ? YTMError(status: 404) : nil)
        defer { gate.open() }
        let pipeline = try gate.pipeline()
        let cover = "https://i.ytimg.com/vi/save/hqdefault.jpg"
        let prefetch = Task { await pipeline.prefetch([cover], pixelEdge: ImagePipeline.cardEdge) }
        try await waitFor { await gate.firstPriority != nil }
        let save = Task { await pipeline.keep(cover, in: root) }
        try await waitFor { await pipeline.transfers.waiterCount == 2 }
        #expect(await gate.firstPriority == URLSessionTask.lowPriority)
        gate.open()
        await save.value
        await prefetch.value

        #expect(await gate.requests.count == (missing ? 2 : 1))
        let file = ImagePipeline.hashedFile(Thumbnail.canonicalKey(cover), in: root.appending(path: "Artwork"))
        #expect(try !Data(contentsOf: file).isEmpty)
    }

    @Test func prefetchesAndVisibleLoadsCoalesceOntoInFlightLargerTiersWithTheSameCrop() async throws {
        let gate = ArtworkGate()
        defer { gate.open() }
        let pipeline = try gate.pipeline()
        let cover = "https://lh3.googleusercontent.com/tiers=w544-h544"
        let small = "//lh3.googleusercontent.com/tiers=w120-h120"
        let avatar = "//lh3.googleusercontent.com/tiers=w120-h120-c"
        let player = Task { await pipeline.image(for: cover, pixelEdge: ImagePipeline.playerEdge) }
        try await waitFor { await gate.firstPriority != nil }

        await pipeline.prefetch([small], pixelEdge: ImagePipeline.cardEdge)
        await pipeline.prefetch([small], pixelEdge: ImagePipeline.smallEdge)
        #expect(await gate.requests.count == 1)
        await pipeline.prefetch([avatar], pixelEdge: ImagePipeline.smallEdge)
        #expect(await gate.requests.count == 2, "a different crop still needs its own bytes")

        let row = Task { await pipeline.image(for: small, pixelEdge: ImagePipeline.smallEdge) }
        try await waitFor { await pipeline.transfers.waiterCount == 2 }
        #expect(await gate.requests.count == 2, "visible smaller tier joins the in-flight player transfer")
        gate.open()
        #expect(await row.value?.width == ImagePipeline.smallEdge)
        #expect(await player.value?.width == 192)
    }

    @Test func queuedRowsSkipCardsLoadedWhileTheyWaited() async throws {
        let gate = ArtworkGate()
        defer { gate.open() }
        let pipeline = try gate.pipeline()
        let first = "https://lh3.googleusercontent.com/first=w120-h120"
        let next = "https://lh3.googleusercontent.com/next=w120-h120"
        let rows = Task { await pipeline.prefetch([first, next], pixelEdge: ImagePipeline.smallEdge, width: 1) }
        try await waitFor { await gate.firstPriority != nil }
        #expect(await pipeline.image(for: next, pixelEdge: ImagePipeline.cardEdge) != nil)
        gate.open()
        await rows.value
        #expect(await gate.requests.count == 2, "a card fetched during the wait already covers the next row")
    }

    @Test func aDifferentQueryKeepsItsOwnArtworkRequest() async throws {
        let gate = ArtworkGate()
        defer { gate.open() }
        let pipeline = try gate.pipeline()
        let base = "https://i.ytimg.com/vi/version/hqdefault.jpg?"
        let prefetch = Task { await pipeline.prefetch([base + "v=1"], pixelEdge: ImagePipeline.cardEdge) }
        try await waitFor { await gate.firstPriority != nil }
        let row = Task { await pipeline.image(for: base + "v=2", pixelEdge: ImagePipeline.smallEdge) }
        try await waitFor { await gate.requests.count == 2 }
        #expect(await row.value != nil)
        #expect(await gate.firstPriority == URLSessionTask.lowPriority)
        gate.open()
        await prefetch.value
    }

    @Test func aReloadMustNotPickUpAnOrdinaryPrefetch() async throws {
        let gate = ArtworkGate()
        defer { gate.open() }
        let pipeline = try gate.pipeline()
        let cover = "https://i.ytimg.com/vi/reload/hqdefault.jpg"
        let url = try #require(ImagePipeline.requestURL(cover, edge: ImagePipeline.smallEdge))
        let prefetch = Task { await pipeline.prefetch([cover], pixelEdge: ImagePipeline.smallEdge) }
        try await waitFor { await gate.firstPriority != nil }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let reload = Task { try await pipeline.transfers.data(for: request, stale: nil) }
        try await waitFor { await gate.requests.count == 2 }
        #expect(try await !reload.value.data.isEmpty)
        #expect(await gate.firstPriority == URLSessionTask.lowPriority)
        gate.open()
        await prefetch.value
    }

    @Test func prefetchLimitsConcurrencyDeduplicatesVariantsAndSkipsLargerMemory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ytm-prefetch-width-\(UUID().uuidString)")
        let cache = URLCache(memoryCapacity: 4 << 20, diskCapacity: 0, directory: nil)
        let tracker = ConcurrencyTracker()
        let jpeg = try #require(ImagePipeline.jpeg(image(64, 64) { _, _ in (40, 160, 220) }))
        let pipeline = ImagePipeline(cache: cache, keptFolder: root.appending(path: "Artwork")) { _, _, _, _ in
            tracker.enter()
            defer { tracker.leave() }
            try? await Task.sleep(for: .milliseconds(20))
            return jpeg
        }

        func urls(_ prefix: String, count: Int) -> [String] {
            (0..<count).map { "https://lh3.googleusercontent.com/\(prefix)\($0)=w120-h120-l80-rj" }
        }

        // Explicit width caps concurrent loader calls to at most two
        await pipeline.prefetch(urls("two", count: 6), pixelEdge: ImagePipeline.smallEdge, width: 2)
        #expect(tracker.snapshot().total == 6)
        #expect(tracker.snapshot().peak <= 2)

        // Left alone, it's eight at once
        tracker.reset()
        await pipeline.prefetch(urls("cap", count: 12), pixelEdge: ImagePipeline.smallEdge)
        #expect(tracker.snapshot().total == 12)
        #expect(tracker.snapshot().peak <= 8)

        // FIFE size variants dedupe to one request and a larger in-memory tier skips network entirely
        tracker.reset()
        let hotInMemory = "https://lh3.googleusercontent.com/hotmem=w120-h120-l80-rj"
        pipeline.memory.insert(try image(128, 128) { _, _ in (120, 80, 200) }, for: ImagePipeline.key(hotInMemory, ImagePipeline.playerEdge))
        await pipeline.prefetch([
            "https://lh3.googleusercontent.com/samefife=w120-h120-l80-rj",
            "https://lh3.googleusercontent.com/samefife=w544-h544-l80-rj",
            hotInMemory,
        ], pixelEdge: ImagePipeline.smallEdge, width: 4)
        #expect(tracker.snapshot().total == 1)
    }
}
