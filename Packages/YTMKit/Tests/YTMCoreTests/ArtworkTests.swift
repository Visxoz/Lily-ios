import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import YTMCore

private func image(_ width: Int = 8, _ height: Int = 8, _ colour: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> CGImage {
    var bytes = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let (r, g, b) = colour(x, y)
            bytes.replaceSubrange((y * width + x) * 4..<(y * width + x) * 4 + 3, with: [r, g, b])
        }
    }
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
    return try #require(CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
        decode: nil, shouldInterpolate: false, intent: .defaultIntent
    ))
}

private actor ArtworkGate {
    private let firstError: (any Error)?
    private let release = AsyncStream<Void>.makeStream()
    private(set) var requests: [URLRequest] = []
    private var priority: ArtworkPriority?
    var firstPriority: Float? { priority?.priority }
    private(set) var cancelled = false

    init(firstError: (any Error)? = nil) {
        self.firstError = firstError
    }

    nonisolated func pipeline() throws -> ImagePipeline {
        let cache = URLCache(memoryCapacity: 0, diskCapacity: 0, directory: nil)
        let jpeg = try #require(ImagePipeline.jpeg(image(192, 192) { _, _ in (20, 80, 140) }))
        return ImagePipeline(cache: cache, keptFolder: URL.temporaryDirectory.appending(path: UUID().uuidString)) {
            request, _, priority, _ in
            try await self.load(request, priority: priority)
            return jpeg
        }
    }

    nonisolated func open() {
        release.continuation.finish()
    }

    // Hold only the first transfer so a stray second one shows up in the count
    private func load(_ request: URLRequest, priority: ArtworkPriority) async throws {
        requests.append(request)
        guard requests.count == 1 else { return }
        self.priority = priority
        for await _ in release.stream { break }
        cancelled = Task.isCancelled
        try Task.checkCancellation()
        if let firstError { throw firstError }
    }
}

private func waitForArtwork(_ ready: () async -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(5)
    while !(await ready()) {
        guard ContinuousClock.now < end else { throw URLError(.timedOut) }
        try await Task.sleep(for: .milliseconds(1))
    }
}

private actor RequestRecorder {
    private(set) var requests: [URLRequest] = []

    func record(_ request: URLRequest) {
        requests.append(request)
    }
}

@Suite struct ArtworkPaletteTests {
    @Test func roundTripsHSL() {
        for colour in [RGB(r: 1, g: 0, b: 0), RGB(r: 0.2, g: 0.6, b: 0.4), RGB(r: 0.5, g: 0.5, b: 0.5), RGB(r: 0.1, g: 0.2, b: 0.9)] {
            let (h, s, l) = ArtworkPalette.hsl(colour)
            let back = ArtworkPalette.rgb(h, s, l)
            #expect(abs(back.r - colour.r) < 1e-9 && abs(back.g - colour.g) < 1e-9 && abs(back.b - colour.b) < 1e-9)
        }
    }

    @Test func accentKeepsTheHueAndDarkens() throws {
        let accent = ArtworkPalette.accent(try image { _, _ in (230, 20, 20) })
        #expect(accent.r > accent.g && accent.r > accent.b)
        #expect(accent.r < 180.0 / 255, "dark enough for white text")
        let bright = try #require(ArtworkPalette.vivid(accent), "red artwork has a hue")
        #expect(bright.r > accent.r, "brighter")
        #expect(bright.r > bright.g && bright.r > bright.b, "same hue")
        #expect(ArtworkPalette.vivid(ArtworkPalette.accent(try image { _, _ in (128, 128, 128) })) == nil, "no hue to follow")
    }

    @Test func followsMutedAndMixedArtwork() throws {
        let blue = try #require(ArtworkPalette.vivid(ArtworkPalette.accent(try image { _, _ in (90, 100, 130) })), "a bluish photo has a hue")
        #expect(blue.b > blue.r && blue.b > blue.g)

        // Red and cyan halves, which average to grey.
        let halves = try #require(ArtworkPalette.vivid(ArtworkPalette.accent(try image { x, _ in x < 4 ? (230, 20, 20) : (20, 230, 230) })))
        let hue = ArtworkPalette.hsl(halves).h
        #expect(!(15..<165).contains(hue) && !(195..<345).contains(hue), "red or cyan")

        // A quarter of sky over beige buildings, the dull area the larger.
        let sky = try #require(ArtworkPalette.vivid(ArtworkPalette.accent(try image { _, y in y < 2 ? (90, 150, 220) : (200, 170, 130) })))
        #expect(sky.b > sky.r, "the sky, not the beige")

        #expect(ArtworkPalette.vivid(ArtworkPalette.accent(try image { _, _ in (40, 36, 32) })) == nil, "a cast isn't a colour")
        let yellow = ArtworkPalette.accent(try image { _, _ in (240, 220, 20) })
        #expect(ArtworkPalette.luminance(yellow) <= 0.18, "white text still reads on it")
    }

    @Test func makesAccentsReadableInEachLook() {
        let green = RGB(hex: 0x1db954)
        #expect(ArtworkPalette.luminance(ArtworkPalette.readable(green, look: .light)) <= 0.18, "darkened on white")
        let red = RGB(hex: 0xff0033)
        #expect(ArtworkPalette.readable(red, look: .dark) == red, "already fine on black")
        let blue = RGB(hex: 0x0000ff)
        #expect(ArtworkPalette.luminance(ArtworkPalette.readable(blue, look: .black)) >= 0.175, "lightened on black")
        let fixed = ArtworkPalette.readable(RGB(hex: 0xeeee22), look: .dark)
        #expect(ArtworkPalette.luminance(fixed) <= 0.3, "dark enough behind white icons")
        #expect(fixed.r > fixed.b, "keeps its hue")
    }

    @Test func meshKeepsColoursWhereTheySit() throws {
        let mesh = ArtworkPalette.colours(try image { _, y in y < 4 ? (230, 20, 20) : (255, 255, 255) }).mesh
        #expect(mesh.count == ArtworkPalette.meshEdge * ArtworkPalette.meshEdge)
        let (top, bottom) = (mesh[0], mesh[mesh.count - 1])
        #expect(top.r > top.g && top.r > top.b, "red at the top, where the artwork has it")
        #expect(abs(bottom.r - bottom.g) < 0.01 && abs(bottom.g - bottom.b) < 0.01, "white stays grey")
        #expect(mesh.allSatisfy { ArtworkPalette.luminance($0) <= 0.18 }, "white text reads across it")
    }

    @Test func readsAWideThumbnailAsShownCroppedToASquare() throws {
        // Blue in the middle, between black bars that a square crop leaves out.
        let (accent, mesh) = ArtworkPalette.colours(try image(16, 8) { x, _ in (4..<12).contains(x) ? (40, 80, 220) : (0, 0, 0) })
        #expect(accent.b > accent.r && accent.b > accent.g)
        #expect(mesh.allSatisfy { $0.b > $0.r + 0.05 }, "no cell takes the bars")
    }
}

@Suite struct ImagePipelineTests {
    private func isWide(_ url: String) -> Bool {
        Thumbnail.fifeIndex(in: url).map { Thumbnail.isWide(normalised: url, eq: $0) } ?? false
    }

    @Test func asksForTheSizeDrawnAndCropsBannersServerSide() {
        let square = "https://lh3.googleusercontent.com/abc=w120-h120-l90-rj"
        #expect(ImagePipeline.requestURL(square, edge: 240)?.absoluteString == "https://lh3.googleusercontent.com/abc=w240-h240-l80-rw")
        #expect(ImagePipeline.requestURL(square, edge: ImagePipeline.cardEdge)?.absoluteString
            == "https://lh3.googleusercontent.com/abc=w384-h384-l80-rw")
        #expect(ImagePipeline.requestURL(square, edge: 544)?.absoluteString == "https://lh3.googleusercontent.com/abc=w544-h544-l80-rj")
        #expect(ImagePipeline.requestURL(square, edge: 800)?.absoluteString == "https://lh3.googleusercontent.com/abc=w800-h800-l80-rj")
        #expect(ImagePipeline.requestURL(square, edge: ImagePipeline.playerEdge)?.absoluteString
            == "https://lh3.googleusercontent.com/abc=w1080-h1080-l80-rj")
        #expect(ImagePipeline.requestURL("//lh3.googleusercontent.com/abc=w60-h60", edge: 90)?.absoluteString
            == "https://lh3.googleusercontent.com/abc=w90-h90-l80-rw")
        #expect(ImagePipeline.requestURL("https://yt3.ggpht.com/avatar=s800-c-k-no-rj", edge: 128)?.absoluteString
            == "https://yt3.ggpht.com/avatar=w128-h128-c-l80-rw")

        let banner = "https://lh3.googleusercontent.com/abc=w1440-h600-p-l90-rj"
        #expect(isWide(banner))
        #expect(isWide("https://yt3.ggpht.com/abc=w1440-h600-p-l90-rj"))
        #expect(ImagePipeline.requestURL(banner, edge: 360)?.absoluteString == "https://lh3.googleusercontent.com/abc=h360-l80-rj")
        #expect(ImagePipeline.requestURL(banner, edge: 1020, maxWidth: 1179)?.absoluteString
            == "https://lh3.googleusercontent.com/abc=w1216-h1024-p-l80-rj")
        // 1-2 pt safe-area jitter maps to the same quantised banner key
        #expect(ImagePipeline.key(banner, 1018, maxWidth: 1179) == ImagePipeline.key(banner, 1022, maxWidth: 1181))

        let ytimg = "https://i.ytimg.com/vi/x/hqdefault.jpg"
        #expect(ImagePipeline.requestURL(ytimg, edge: 120)?.absoluteString == ytimg)
        #expect(ImagePipeline.requestURL("https://example.com/a.jpg", edge: 120) == nil, "not on the allowlist")

        // Public banner quantisation rounds up to 64 px steps clamped to [64, cap]
        #expect(ImagePipeline.quantised(1) == 64)
        #expect(ImagePipeline.quantised(65) == 128)
        #expect(ImagePipeline.quantised(1020) == 1024)
        #expect(ImagePipeline.quantised(4096) == 2048)
    }

    @Test func thumbnailFastPathMatchesResizableHostsAndRejectsEdgeCases() {
        #expect(Thumbnail.fifeIndex(in: "https://LH3.GOOGLEUSERCONTENT.COM/abc=w120-h120") != nil)
        #expect(Thumbnail.fifeIndex(in: "https://googleusercontent.com/abc=w120-h120") != nil)
        #expect(Thumbnail.fifeIndex(in: "https://ggpht.com/avatar=s88") != nil)
        #expect(Thumbnail.fifeIndex(in: "//yt3.GGPHT.com:443/avatar=s88") != nil)
        #expect(Thumbnail.fifeIndex(in: "https://evilgoogleusercontent.com/a=w120") == nil)
        #expect(Thumbnail.fifeIndex(in: "https://googleusercontent.com.evil.com/a=w120") == nil)
        #expect(Thumbnail.fifeIndex(in: "https://.googleusercontent.com/a=w120") == nil)
        #expect(Thumbnail.fifeIndex(in: "https://i.ytimg.com/vi/x/hqdefault.jpg") == nil)

        #expect(Thumbnail.fifeIndex(in: "https://lh3.googleusercontent.com/abc=w120-h120") != nil)
        #expect(Thumbnail.fifeIndex(in: "https://lh3.googleusercontent.com/abc=") == nil)
        #expect(Thumbnail.fifeIndex(in: "https://lh3.googleusercontent.com/abc?foo=w120") == nil)
        #expect(Thumbnail.fifeIndex(in: "https://lh3.googleusercontent.com/abc=w120?foo") == nil)
        #expect(Thumbnail.fifeIndex(in: "https://lh3.googleusercontent.com/abc=w120/bar") == nil)
        #expect(Thumbnail.fifeIndex(in: "https://lh3.googleusercontent.com/abc=w120#top") == nil)
        #expect(Thumbnail.fifeIndex(in: "https://lh3.googleusercontent.com=w120") == nil)

        // -c crop flag matched only as a whole hyphen-delimited token
        #expect(Thumbnail.resized("https://lh3.googleusercontent.com/a=w120-h120-c-l90-rj", edge: 240)
            == "https://lh3.googleusercontent.com/a=w240-h240-c-l80-rj")
        #expect(Thumbnail.resized("https://lh3.googleusercontent.com/a=w120-h120-cc-l90-rj", edge: 240)
            == "https://lh3.googleusercontent.com/a=w240-h240-l80-rj")
        #expect(isWide("https://LH3.GOOGLEUSERCONTENT.COM/a=w1440-h600"))
        #expect(!isWide("https://lh3.googleusercontent.com/a=w600-h600-l90-rj"))
    }

    @Test func snapsSquareSizesToThreeCanonicalTiers() {
        #expect(ImagePipeline.smallEdge == 128)
        #expect(ImagePipeline.cardEdge == 384)
        #expect(ImagePipeline.playerEdge == 1080, "Now Playing's 3x artwork is never drawn upscaled")
        for edge in [64, 90, 128, 168] {
            #expect(ImagePipeline.canonicalEdge(for: edge) == ImagePipeline.smallEdge)
        }
        for edge in [169, 216, 288, 337, 384, 468, 480] {
            #expect(ImagePipeline.canonicalEdge(for: edge) == ImagePipeline.cardEdge)
        }
        for edge in [481, 544, 768, 800, 1062, 1080, 1290] {
            #expect(ImagePipeline.canonicalEdge(for: edge) == ImagePipeline.playerEdge)
        }
    }

    @Test func sharesOneDecodeForArtworkStoredAtDifferentSizes() {
        let row = "https://lh3.googleusercontent.com/abc=w120-h120-l90-rj"
        let header = "https://lh3.googleusercontent.com/abc=w544-h544-l90-rj"
        #expect(ImagePipeline.key(row, 128) == ImagePipeline.key(header, 128))
        #expect(ImagePipeline.key(row, 128) != ImagePipeline.key(row, 800))
        let banner = "https://lh3.googleusercontent.com/abc=w1440-h600-p-l90-rj"
        #expect(ImagePipeline.key(banner, 360) != ImagePipeline.key(row, 360), "a banner keeps its own shape")
        #expect(ImagePipeline.key(banner, 360) == ImagePipeline.key("https://lh3.googleusercontent.com/abc=w540-h225-p-l90-rj", 360))
    }

    @Test func decodedCoversStayInsideTheirBudgetAndEvictTheLeastRecentlyUsedFirst() throws {
        let small = try image(16, 16) { _, _ in (0, 30, 80) }
        let large = try image(128, 128) { _, _ in (40, 20, 50) }
        let cost = small.bytesPerRow * small.height
        let cache = MemoryCache(limit: cost * 2)
        cache.insert(small, for: "a")
        cache.insert(small, for: "b")
        #expect(cache["a"] === small)
        cache.insert(small, for: "c")
        #expect(cache["b"] == nil)
        cache.insert(small, for: "a")
        cache.insert(large, for: "too large")
        #expect(cache["too large"] == nil)
        #expect(cache["a"] === small && cache["c"] === small)
        cache.setLimit(cost, keeping: ["a"])
        #expect(cache["a"] === small && cache["c"] == nil)
        cache.insert(small, for: "b")
        #expect(cache["a"] == nil && cache["b"] === small)
        cache.setLimit(cost * 2, keeping: [])
        cache.insert(small, for: "c")
        #expect(cache["b"] === small && cache["c"] === small)
    }

    @Test func keepsOnlyThePlayingSongsArtworkWhileHidden() throws {
        let pipeline = ImagePipeline()
        // Blank, as only its cost counts here.
        func art(_ edge: Int) throws -> CGImage {
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let provider = try #require(CGDataProvider(data: Data(count: edge * edge * 4) as CFData))
            return try #require(CGImage(
                width: edge, height: edge, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: edge * 4, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ))
        }
        let player = try art(ImagePipeline.playerEdge), small = try art(ImagePipeline.smallEdge)
        func store(_ url: String) {
            pipeline.memory.insert(player, for: ImagePipeline.key(url, ImagePipeline.playerEdge))
            pipeline.memory.insert(small, for: ImagePipeline.key(url, ImagePipeline.smallEdge))
        }
        func held(_ url: String) -> Bool {
            [ImagePipeline.playerEdge, ImagePipeline.smallEdge].allSatisfy { pipeline.cachedImage(for: url, pixelEdge: $0) != nil }
        }
        let earlier = "https://i.ytimg.com/vi/earlier/hqdefault.jpg"
        let playing = "https://i.ytimg.com/vi/playing/hqdefault.jpg"
        let next = "https://i.ytimg.com/vi/next/hqdefault.jpg"
        store(earlier)
        store(playing)
        pipeline.setHidden(true, keeping: playing)
        #expect(pipeline.cachedImage(for: earlier, pixelEdge: ImagePipeline.playerEdge) == nil)
        #expect(pipeline.cachedImage(for: earlier, pixelEdge: ImagePipeline.smallEdge) == nil)
        #expect(held(playing), "Now Playing has its cover on the app's return")
        // NSCache enforces its limit lazily, so the room is checked by sum.
        let song = player.bytesPerRow * player.height + small.bytesPerRow * small.height
        #expect(2 * song <= ImagePipeline.hiddenLimit, "the next song's prefetch fits beside it")
        store(next)
        pipeline.setHidden(false)
        #expect(held(playing) && held(next), "growing again drops nothing")
        pipeline.purge(keeping: next)
        #expect(held(next) && !held(playing), "a memory warning keeps only the playing song's")
    }

    @Test(arguments: [ImagePipeline.smallEdge, ImagePipeline.cardEdge])
    func aRowTakesThePrefetchedBytesEvenWhenTheCacheCannotStoreThem(prefetchEdge: Int) async throws {
        let gate = ArtworkGate()
        defer { gate.open() }
        let pipeline = try gate.pipeline()
        let cover = "https://i.ytimg.com/vi/shared/hqdefault.jpg?version=1"
        let prefetch = Task { await pipeline.prefetch([cover], pixelEdge: prefetchEdge) }
        try await waitForArtwork { await gate.firstPriority != nil }
        #expect(await gate.firstPriority == URLSessionTask.lowPriority)

        let row = Task { await pipeline.image(for: cover, pixelEdge: ImagePipeline.smallEdge) }
        try await waitForArtwork { await pipeline.transfers.waiterCount == 2 }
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
        try await waitForArtwork { await gate.firstPriority != nil }
        let row = attached ? Task { await pipeline.image(for: cover, pixelEdge: ImagePipeline.smallEdge) } : nil
        if attached { try await waitForArtwork { await pipeline.transfers.waiterCount == 2 } }

        prefetch.cancel()
        await prefetch.value
        if let row {
            #expect(await pipeline.transfers.waiterCount == 1)
            row.cancel()
            #expect(await row.value == nil)
        }
        try await waitForArtwork { await gate.cancelled }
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
        try await waitForArtwork { await gate.firstPriority != nil }
        let row = Task { await pipeline.image(for: cover, pixelEdge: ImagePipeline.smallEdge) }
        try await waitForArtwork { await pipeline.transfers.waiterCount == 2 }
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
        try await waitForArtwork { await gate.firstPriority != nil }
        #expect(await gate.firstPriority == URLSessionTask.lowPriority)
        let playing = Task { await pipeline.image(for: cover, pixelEdge: ImagePipeline.playerEdge) }
        try await waitForArtwork { await gate.firstPriority == URLSessionTask.highPriority }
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
        try await waitForArtwork { await gate.firstPriority != nil }
        let save = Task { await pipeline.keep(cover, in: root) }
        try await waitForArtwork { await pipeline.transfers.waiterCount == 2 }
        #expect(await gate.firstPriority == URLSessionTask.lowPriority)
        gate.open()
        await save.value
        await prefetch.value

        #expect(await gate.requests.count == (missing ? 2 : 1))
        let file = ImagePipeline.keptFile(cover, in: root.appending(path: "Artwork"))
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
        try await waitForArtwork { await gate.firstPriority != nil }

        await pipeline.prefetch([small], pixelEdge: ImagePipeline.cardEdge)
        await pipeline.prefetch([small], pixelEdge: ImagePipeline.smallEdge)
        #expect(await gate.requests.count == 1)
        await pipeline.prefetch([avatar], pixelEdge: ImagePipeline.smallEdge)
        #expect(await gate.requests.count == 2, "a different crop still needs its own bytes")

        let row = Task { await pipeline.image(for: small, pixelEdge: ImagePipeline.smallEdge) }
        try await waitForArtwork { await pipeline.transfers.waiterCount == 2 }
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
        try await waitForArtwork { await gate.firstPriority != nil }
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
        try await waitForArtwork { await gate.firstPriority != nil }
        let row = Task { await pipeline.image(for: base + "v=2", pixelEdge: ImagePipeline.smallEdge) }
        try await waitForArtwork { await gate.requests.count == 2 }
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
        try await waitForArtwork { await gate.firstPriority != nil }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let reload = Task { try await pipeline.transfers.data(for: request, stale: nil) }
        try await waitForArtwork { await gate.requests.count == 2 }
        #expect(try await !reload.value.data.isEmpty)
        #expect(await gate.firstPriority == URLSessionTask.lowPriority)
        gate.open()
        await prefetch.value
    }

    @Test func reusesLargerDiskAndKeptVariantsWithZeroNetworkRequests() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ytm-art-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func diskCache() -> URLCache {
            URLCache(memoryCapacity: 0, diskCapacity: 16 << 20, directory: root.appending(path: "cache"))
        }
        let cover = "https://lh3.googleusercontent.com/reuse=w120-h120-l80-rj"
        let largeURL = try #require(ImagePipeline.requestURL(cover, edge: ImagePipeline.playerEdge))
        let largeJPEG = try #require(ImagePipeline.jpeg(image(800, 800) { x, _ in (UInt8(x % 256), 40, 200) }))
        let response = try #require(HTTPURLResponse(
            url: largeURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "public, max-age=86400"]
        ))
        let request = URLRequest(url: largeURL)
        diskCache().storeCachedResponse(CachedURLResponse(response: response, data: largeJPEG), for: request)
        // Read through a new cache so the test waits for URLCache's background write
        let cache = diskCache()
        try await waitForArtwork { cache.cachedResponse(for: request)?.data == largeJPEG }
        let keptFolder = root.appending(path: "Artwork")
        let recorder = RequestRecorder()
        let pipeline = ImagePipeline(cache: cache, keptFolder: keptFolder) { request, _, _, _ in
            await recorder.record(request)
            throw YTMError(.network, "network disabled in test")
        }
        #expect(await pipeline.diskCacheBytes() > 0)

        // `cachedOnDisk` and `image(for:)` both downsample locally from the cached player tier
        let diskSmall = try #require(await pipeline.cachedOnDisk(for: cover, pixelEdge: ImagePipeline.smallEdge))
        #expect((diskSmall.width, diskSmall.height) == (128, 128))
        let card = try #require(await pipeline.image(for: cover, pixelEdge: 468))
        #expect((card.width, card.height) == (384, 384))
        await pipeline.prefetch([cover], pixelEdge: ImagePipeline.smallEdge)
        #expect(await recorder.requests.isEmpty, "larger disk tier serves smaller requests with zero wire bytes")

        // Larger in-memory image also downscales locally even with an empty disk cache
        let memOnly = "https://lh3.googleusercontent.com/memonly=w120-h120-l80-rj"
        pipeline.memory.insert(try image(800, 800) { _, _ in (200, 100, 50) }, for: ImagePipeline.key(memOnly, ImagePipeline.playerEdge))
        await pipeline.prefetch([memOnly], pixelEdge: ImagePipeline.smallEdge)
        let fromMemory = try #require(await pipeline.image(for: memOnly, pixelEdge: ImagePipeline.smallEdge))
        #expect((fromMemory.width, fromMemory.height) == (128, 128))
        #expect(await recorder.requests.isEmpty, "larger memory tier downscales without hitting the wire")

        // Offline artwork saved under canonical key serves any size variant with zero network calls
        let offlineSmall = "https://lh3.googleusercontent.com/offline=w120-h120-l80-rj"
        let offlineHeader = "https://lh3.googleusercontent.com/offline=w544-h544-l80-rj"
        _ = try #require(pipeline.keepEmbedded(largeJPEG, for: offlineSmall, in: root))
        let fromKept = try #require(await pipeline.image(for: offlineHeader, pixelEdge: ImagePipeline.cardEdge))
        #expect((fromKept.width, fromKept.height) == (384, 384))
        #expect(await recorder.requests.isEmpty)

        // Legacy raw-URL SHA256 offline artwork stays readable and migrates to canonical on `keepOnly`
        let legacyURL = "https://lh3.googleusercontent.com/legacy=w120-h120-l80-rj"
        let legacyFile = keptFolder.appending(path: SHA256.hash(data: Data(legacyURL.utf8)).hex)
        let canonicalFile = keptFolder.appending(path: SHA256.hash(data: Data(Thumbnail.canonicalKey(legacyURL).utf8)).hex)
        try largeJPEG.write(to: legacyFile)
        #expect(ImagePipeline.keptFile(legacyURL, in: keptFolder) == legacyFile)
        await pipeline.keepOnly([legacyURL], in: root)
        #expect(FileManager.default.fileExists(atPath: canonicalFile.path(percentEncoded: false)), "legacy file migrated to canonical")
        #expect(!FileManager.default.fileExists(atPath: legacyFile.path(percentEncoded: false)))
        #expect(ImagePipeline.keptFile("https://lh3.googleusercontent.com/legacy=w544-h544-l80-rj", in: keptFolder) == canonicalFile)
    }

    @Test func deduplicatesConcurrentKeepDownloadsAcrossSizeVariants() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ytm-keep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = URLCache(memoryCapacity: 4 << 20, diskCapacity: 0, directory: nil)
        let jpeg = try #require(ImagePipeline.jpeg(image(128, 128) { _, _ in (10, 200, 10) }))
        let recorder = RequestRecorder()
        let (started, didStart) = AsyncStream.makeStream(of: Void.self)
        let (release, doRelease) = AsyncStream.makeStream(of: Void.self)
        let pipeline = ImagePipeline(cache: cache, keptFolder: root.appending(path: "Artwork")) { request, _, _, _ in
            await recorder.record(request)
            didStart.yield()
            for await _ in release { break }
            return jpeg
        }

        let first = Task { await pipeline.keep("https://lh3.googleusercontent.com/album=w120-h120-l80-rj", in: root) }
        for await _ in started { break }
        let second = Task { await pipeline.keep("https://lh3.googleusercontent.com/album=w544-h544-l80-rj", in: root) }
        try? await Task.sleep(for: .milliseconds(20))
        doRelease.yield()
        await first.value
        await second.value
        #expect(await recorder.requests.count == 1, "concurrent keeps on the same cover fetch once")
    }

    @Test(arguments: [false, true])
    func visibleArtworkPromotesAnOfflineSaveWithoutStartingAnotherTransfer(earlierMiss: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = URLCache(memoryCapacity: 0, diskCapacity: 0, directory: nil)
        let cover = "https://lh3.googleusercontent.com/promote=w120-h120-l80-rj"
        let url = try #require(ImagePipeline.requestURL(cover, edge: ImagePipeline.playerEdge))
        let task = HTTP.media.dataTask(with: url)
        defer { task.cancel() }
        let jpeg = try #require(ImagePipeline.jpeg(image { _, _ in (0, 120, 20) }))
        let recorder = RequestRecorder()
        let (started, didStart) = AsyncStream.makeStream(of: Void.self)
        let (release, doRelease) = AsyncStream.makeStream(of: Void.self)
        let pipeline = ImagePipeline(cache: cache, keptFolder: root.appending(path: "Artwork")) { request, _, priority, _ in
            await recorder.record(request)
            if !request.allowsConstrainedNetworkAccess { throw YTMError(status: 404) }
            priority.configure(task)
            didStart.yield()
            for await _ in release { break }
            return jpeg
        }
        if earlierMiss { await pipeline.prefetch([cover], pixelEdge: ImagePipeline.playerEdge) }
        async let saved: Void = pipeline.keep(cover, in: root)
        for await _ in started { break }
        #expect(task.priority == URLSessionTask.lowPriority)
        async let visible = pipeline.image(for: cover, pixelEdge: ImagePipeline.playerEdge)
        try await waitForArtwork { await pipeline.transfers.waiterCount >= 2 }
        #expect(task.priority == URLSessionTask.highPriority)
        #expect(ArtworkPriority.prefetch.priority == URLSessionTask.lowPriority)
        doRelease.finish()
        let result = await visible
        await saved
        #expect(result != nil)
        #expect(pipeline.hasKept(cover, in: root))
        #expect(await recorder.requests.count == (earlierMiss ? 2 : 1))
    }

    @Test func releasesTheDuplicateOnlyOnceArtworkIsSafeOffline() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ytm-art-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Artwork")
        let cache = URLCache(memoryCapacity: 1 << 20, diskCapacity: 0, directory: nil)
        let jpeg = try #require(ImagePipeline.jpeg(image { _, _ in (90, 10, 20) }))
        let cover = "https://lh3.googleusercontent.com/saved=w120-h120-l80-rj"
        let url = try #require(ImagePipeline.requestURL(cover, edge: ImagePipeline.playerEdge))
        let request = URLRequest(url: url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        cache.storeCachedResponse(CachedURLResponse(response: response, data: jpeg), for: request)
        let pipeline = ImagePipeline(cache: cache, keptFolder: folder) { _, _, _, _ in
            Issue.record("The cached cover should be reused")
            throw YTMError.blocked
        }
        // Block the write with an ordinary file where the folder should be
        try Data().write(to: root)
        await pipeline.keep(cover, in: root)
        #expect(cache.cachedResponse(for: request)?.data == jpeg)
        try FileManager.default.removeItem(at: root)
        await pipeline.keep(cover, in: root)
        #expect(cache.cachedResponse(for: request) == nil)
        #expect(try Data(contentsOf: ImagePipeline.keptFile(cover, in: folder)) == jpeg)
        #expect(await pipeline.image(for: cover, pixelEdge: ImagePipeline.smallEdge) != nil)
    }

    @Test(arguments: [false, true])
    func damagedArtworkNeverSettlesAnOfflineSave(truncated: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = URLCache(memoryCapacity: 1 << 20, diskCapacity: 0, directory: nil)
        let folder = root.appending(path: "Artwork")
        let cover = "https://lh3.googleusercontent.com/damaged=w120-h120"
        let url = try #require(ImagePipeline.requestURL(cover, edge: ImagePipeline.playerEdge))
        let request = URLRequest(url: url)
        let http = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        let good = try #require(ImagePipeline.jpeg(image { _, _ in (120, 10, 40) }))
        let broken = truncated ? good.dropLast(2) : Data("not a picture".utf8)
        let available = Mutex(false)
        let pipeline = ImagePipeline(cache: cache, keptFolder: folder) { request, _, _, _ in
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
            return available.withLock(\.self) ? good : broken
        }
        for ready in [false, true] {
            available.withLock { $0 = ready }
            cache.storeCachedResponse(CachedURLResponse(response: http, data: broken), for: request)
            await pipeline.keep(cover, in: root)
            #expect(pipeline.hasKept(cover, in: root) == ready)
            #expect(cache.cachedResponse(for: request) == nil)
        }
        #expect(try Data(contentsOf: ImagePipeline.keptFile(cover, in: folder)) == good)
    }

    @Test func aJPEGCanHavePaddingAndMetadataAfterItsEndMarker() throws {
        var bytes = try #require(ImagePipeline.jpeg(image { _, _ in (60, 90, 120) }))
        bytes.append(contentsOf: [0, 0, 0, 0])
        bytes.append(contentsOf: "metadata".utf8)
        let decoded = try #require(ImagePipeline.decode(bytes, edge: ImagePipeline.smallEdge))
        #expect((decoded.width, decoded.height) == (8, 8))
    }

    @Test func validatesRIFFWebPPayloadLengthAndRejectsTruncatedFrames() throws {
        // Minimal 1x1 lossless WebP, a 30 byte RIFF payload plus the 8 byte header makes 38 bytes
        let valid = try #require(Data(base64Encoded: "UklGRh4AAABXRUJQVlA4TBEAAAAvAAAAAAfQ//73v/+BiOh/AAA="))
        let decoded = try #require(ImagePipeline.decode(valid, edge: ImagePipeline.smallEdge))
        #expect((decoded.width, decoded.height) == (1, 1))
        #expect(ImagePipeline.decode(valid.dropLast(2), edge: ImagePipeline.smallEdge) == nil, "truncated WebP rejected")
        #expect(ImagePipeline.decode(valid.prefix(10), edge: ImagePipeline.smallEdge) == nil, "truncated RIFF header rejected")
        var padded = valid
        padded.append(contentsOf: [0, 0])
        #expect(ImagePipeline.decode(padded, edge: ImagePipeline.smallEdge) != nil, "trailing bytes allowed")
    }

    @Test func revalidatesWithIfModifiedSinceFallbackAndHintsHTTP3ForGoogleImageHosts() throws {
        let url = try #require(URL(string: "https://yt3.ggpht.com/avatar=w128-h128-c-l80-rw"))
        let base = ImagePipeline.request(for: url)
        #expect(base.assumesHTTP3Capable)
        let gstatic = try #require(URL(string: "https://www.gstatic.com/music/liked.png"))
        #expect(ImagePipeline.request(for: gstatic).assumesHTTP3Capable)
        let apple = try #require(URL(string: "https://is1-ssl.mzstatic.com/preview.webp"))
        #expect(!ImagePipeline.request(for: apple).assumesHTTP3Capable)

        let lastModified = "Sun, 06 Nov 1994 08:49:37 GMT"
        let withLastMod = ImagePipeline.StaleCopy(url: url, headers: ["Last-Modified": lastModified], data: Data([1]))
        let imsRequest = ImagePipeline.revalidationRequest(for: base, stale: withLastMod)
        #expect(imsRequest.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(imsRequest.value(forHTTPHeaderField: "If-Modified-Since") == lastModified)

        let withETag = ImagePipeline.StaleCopy(url: url, headers: ["ETag": "\"v1\"", "Last-Modified": lastModified], data: Data([1]))
        #expect(ImagePipeline.revalidationRequest(for: base, stale: withETag).value(forHTTPHeaderField: "If-Modified-Since") == nil)

        let badLastMod = ImagePipeline.StaleCopy(url: url, headers: ["Last-Modified": "not a date"], data: Data([1]))
        #expect(ImagePipeline.revalidationRequest(for: base, stale: badLastMod).value(forHTTPHeaderField: "If-Modified-Since") == nil)

        #expect(ArtworkPriority.onDemand.cachesResponse)
        #expect(ArtworkPriority.prefetch.cachesResponse)
        #expect(!ArtworkPriority.save.cachesResponse && ArtworkPriority.save.priority == URLSessionTask.lowPriority)
    }

    @Test(arguments: [200, 206, 404])
    func emptyPartialAndErrorBodiesAreNeverCachedCovers(status: Int) throws {
        let cache = URLCache(memoryCapacity: 1 << 20, diskCapacity: 0, directory: nil)
        let url = try #require(URL(string: "https://i.ytimg.com/vi/cache/hqdefault.jpg"))
        let request = URLRequest(url: url)
        let http = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        let data = status == 200 ? Data() : Data([42])
        cache.storeCachedResponse(CachedURLResponse(response: http, data: data), for: request)
        guard case .miss = ImagePipeline.cacheLookup(for: request, in: cache) else {
            Issue.record("The response can't provide a complete picture")
            return
        }
        #expect(cache.cachedResponse(for: request) == nil)
    }

    @Test func missingArtworkWaitsBeforeRetryingButTransientErrorsAndExplicitSavesDoNot() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ytm-art-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = URLCache(memoryCapacity: 0, diskCapacity: 0, directory: nil)
        let jpeg = try #require(ImagePipeline.jpeg(image { _, _ in (60, 120, 220) }))
        let recorder = RequestRecorder()
        let available = Mutex(false)
        let pipeline = ImagePipeline(cache: cache, keptFolder: root.appending(path: "Artwork")) { request, _, _, _ in
            await recorder.record(request)
            if request.url?.lastPathComponent == "transient.jpg" { throw YTMError(status: 503) }
            if available.withLock(\.self) { return jpeg }
            throw YTMError(status: 404)
        }
        let cover = "https://i.ytimg.com/vi/example/absent.jpg"
        let transient = "https://i.ytimg.com/vi/example/transient.jpg"
        await pipeline.prefetch([cover], pixelEdge: ImagePipeline.smallEdge)
        #expect(await pipeline.image(for: cover, pixelEdge: ImagePipeline.cardEdge) == nil)
        #expect(await recorder.requests.count == 1)
        await pipeline.clearDiskCache()
        #expect(await pipeline.image(for: cover, pixelEdge: ImagePipeline.cardEdge) == nil)
        #expect(await recorder.requests.count == 2)
        for _ in 0..<2 {
            #expect(await pipeline.image(for: transient, pixelEdge: ImagePipeline.smallEdge) == nil)
        }
        #expect(await recorder.requests.count == 4)
        available.withLock { $0 = true }
        await pipeline.keep(cover, in: root)
        #expect(await recorder.requests.count == 5)
        #expect(await pipeline.image(for: cover, pixelEdge: ImagePipeline.cardEdge) != nil)
    }

    @Test func recoversFromCorruptFreshURLCacheOnFirstLoad() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ytm-corrupt-cache-\(UUID().uuidString)")
        let cache = URLCache(memoryCapacity: 4 << 20, diskCapacity: 0, directory: nil)
        let goodJPEG = try #require(ImagePipeline.jpeg(image(128, 128) { _, _ in (20, 120, 220) }))
        let recorder = RequestRecorder()
        let cacheClearedBeforeLoad = Mutex(false)
        let pipeline = ImagePipeline(cache: cache, keptFolder: root.appending(path: "Artwork")) { request, stale, _, activeCache in
            #expect(stale == nil)
            if let url = request.url {
                let removed = activeCache.cachedResponse(for: URLRequest(url: url)) == nil
                cacheClearedBeforeLoad.withLock { $0 = removed }
            }
            await recorder.record(request)
            return goodJPEG
        }

        // Square path: corrupt fresh entry is evicted and bypassed on the first load
        let square = "https://lh3.googleusercontent.com/corrupt=w120-h120-l80-rj"
        let squareURL = try #require(ImagePipeline.requestURL(square, edge: ImagePipeline.smallEdge))
        let squareResp = try #require(HTTPURLResponse(
            url: squareURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "public, max-age=86400"]
        ))
        cache.storeCachedResponse(
            CachedURLResponse(response: squareResp, data: Data("corrupt-bytes".utf8), userInfo: nil, storagePolicy: .allowed),
            for: URLRequest(url: squareURL)
        )
        let recovered = try #require(await pipeline.image(for: square, pixelEdge: ImagePipeline.smallEdge))
        #expect((recovered.width, recovered.height) == (128, 128))
        let cleared = cacheClearedBeforeLoad.withLock(\.self)
        #expect(cleared, "corrupt entry removed before network reload")

        // Banner path (maxWidth != nil): corrupt fresh entry also recovers on the first load
        let banner = "https://lh3.googleusercontent.com/corruptbanner=w1440-h600-p-l90-rj"
        let bannerURL = try #require(ImagePipeline.requestURL(banner, edge: 128, maxWidth: 256))
        let bannerResp = try #require(HTTPURLResponse(
            url: bannerURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "public, max-age=86400"]
        ))
        cache.storeCachedResponse(
            CachedURLResponse(response: bannerResp, data: Data("corrupt-banner".utf8), userInfo: nil, storagePolicy: .allowed),
            for: URLRequest(url: bannerURL)
        )
        let recoveredBanner = try #require(await pipeline.image(for: banner, pixelEdge: 128, maxWidth: 256))
        #expect((recoveredBanner.width, recoveredBanner.height) == (128, 128))

        let requests = await recorder.requests
        try #require(requests.count == 2)
        #expect(requests[0].cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(requests[1].cachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test func fallsBackToTheExpiredCopyWhenRevalidationFails() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ytm-stale-\(UUID().uuidString)")
        let cache = URLCache(memoryCapacity: 4 << 20, diskCapacity: 0, directory: nil)
        let pipeline = ImagePipeline(cache: cache, keptFolder: root.appending(path: "Artwork")) { _, _, _, _ in
            throw YTMError(.network, "network disabled in test")
        }

        let cover = "https://lh3.googleusercontent.com/expired=w120-h120-l80-rj"
        let coverURL = try #require(ImagePipeline.requestURL(cover, edge: ImagePipeline.smallEdge))
        let response = try #require(HTTPURLResponse(
            url: coverURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Date": "Sun, 06 Nov 1994 08:49:37 GMT"]
        ))
        let jpeg = try #require(ImagePipeline.jpeg(image(128, 128) { _, _ in (30, 90, 160) }))
        cache.storeCachedResponse(
            CachedURLResponse(response: response, data: jpeg, userInfo: nil, storagePolicy: .allowed), for: URLRequest(url: coverURL)
        )
        #expect(ImagePipeline.cacheLookup(for: URLRequest(url: coverURL), in: cache).stale != nil)
        let fallback = try #require(await pipeline.image(for: cover, pixelEdge: ImagePipeline.smallEdge))
        #expect((fallback.width, fallback.height) == (128, 128))

        let uncached = "https://lh3.googleusercontent.com/uncached=w120-h120-l80-rj"
        #expect(await pipeline.image(for: uncached, pixelEdge: ImagePipeline.smallEdge) == nil, "nothing to fall back to")
    }

    @Test func decodesWithTheShorterSideAtTheEdge() throws {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try image(400, 300) { x, _ in (UInt8(x % 256), 0, 0) }, nil)
        #expect(CGImageDestinationFinalize(destination))
        let scaled = try #require(ImagePipeline.decode(data as Data, edge: 150))
        #expect((scaled.width, scaled.height) == (200, 150))
        let whole = try #require(ImagePipeline.decode(data as Data, edge: 600))
        #expect((whole.width, whole.height) == (400, 300), "never scaled up")
        #expect(ImagePipeline.decode(Data("not an image".utf8), edge: 100) == nil)
        let kept = try #require(ImagePipeline.jpeg(scaled).flatMap { ImagePipeline.decode($0, edge: 150) })
        #expect((kept.width, kept.height) == (200, 150), "kept as JPEG and read back")
    }

    @Test func keptArtworkIsSweptInItsOwnFolderAlone() async throws {
        let folders = (0..<2).map { _ in FileManager.default.temporaryDirectory.appending(path: "ytm-tests-\(UUID().uuidString)") }
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        let strays = folders.map { $0.appending(path: "Artwork/stray") }
        for stray in strays {
            try FileManager.default.createDirectory(at: stray.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: stray)
        }
        await ImagePipeline.shared.keepOnly([], in: folders[0])
        #expect(strays.map { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) } == [false, true])
    }

    @Test func keepSettlesDisallowedHostsAndKeepEmbeddedWritesCanonicalArtwork() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ytm-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        // Hosts off the allowlist settle to empty without fetching
        await ImagePipeline.shared.keep("https://example.com/disallowed.jpg", in: folder)
        #expect(ImagePipeline.shared.hasKept("https://example.com/disallowed.jpg", in: folder))
        let settled = try Data(contentsOf: ImagePipeline.keptFile("https://example.com/disallowed.jpg", in: folder.appending(path: "Artwork")))
        #expect(settled.isEmpty)

        // Embedded artwork decodes and saves under the canonical key, rejecting corrupt bytes
        let cover = "https://lh3.googleusercontent.com/embedded=w120-h120-l80-rj"
        let picture = try #require(ImagePipeline.jpeg(image(40, 30) { x, _ in (UInt8(x), 0, 0) }))
        #expect(ImagePipeline.shared.keepEmbedded(Data("not an image".utf8), for: cover, in: folder) == nil)
        #expect(!ImagePipeline.shared.hasKept(cover, in: folder))
        let decoded = try #require(ImagePipeline.shared.keepEmbedded(picture, for: cover, in: folder))
        #expect((decoded.width, decoded.height) == (40, 30))
        #expect(ImagePipeline.shared.hasKept("https://lh3.googleusercontent.com/embedded=w544-h544-l80-rj", in: folder))
    }

    @Test func keepOnlySweepsDuplicateLegacyFileWhenCanonicalExists() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ytm-migrate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let artworkFolder = root.appending(path: "Artwork", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: artworkFolder, withIntermediateDirectories: true)
        let url = "https://lh3.googleusercontent.com/dup=w120-h120-l80-rj"
        let canonical = artworkFolder.appending(path: SHA256.hash(data: Data(Thumbnail.canonicalKey(url).utf8)).hex)
        let legacy = artworkFolder.appending(path: SHA256.hash(data: Data(url.utf8)).hex)
        try Data("new".utf8).write(to: canonical)
        try Data("old".utf8).write(to: legacy)
        await ImagePipeline.shared.keepOnly([url], in: root)
        #expect(try Data(contentsOf: canonical) == Data("new".utf8))
        #expect(!FileManager.default.fileExists(atPath: legacy.path(percentEncoded: false)))
    }

    @Test func anExtremeShapeIsBoundedOnItsLongerSide() throws {
        let data = try #require(ImagePipeline.jpeg(image(100, 2_000) { _, y in (UInt8(y % 256), 0, 0) }))
        let bounded = try #require(ImagePipeline.decode(data, edge: 50))
        #expect((bounded.width, bounded.height) == (10, 200), "four times the edge, not the 1000 its shorter side asks")
    }

    @Test func aSquareJPEGIsCutToTheMiddleAndScaledButNeverUp() throws {
        for (width, height, side) in [(800, 600, 512), (300, 200, 200)] {
            let data = try #require(ImagePipeline.jpeg(image(width, height) { x, _ in (UInt8(x % 256), 0, 0) }, square: 512))
            let decoded = try #require(ImagePipeline.decode(data, edge: 1_000))
            #expect((decoded.width, decoded.height) == (side, side))
        }
    }

    @Test func cutsAWideDecodeToTheWidthShownAboutItsMiddle() throws {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        // Blue in the middle, between black bars the cut leaves out.
        CGImageDestinationAddImage(destination, try image(400, 300) { x, _ in (100..<300).contains(x) ? (0, 0, 255) : (0, 0, 0) }, nil)
        #expect(CGImageDestinationFinalize(destination))
        let cut = try #require(ImagePipeline.decode(data as Data, edge: 300, maxWidth: 200))
        #expect((cut.width, cut.height) == (200, 300))
        for x in [0, 199] {
            let colour = try pixel(cut, x: x)
            #expect(colour[2] > 200 && colour[0] < 50, "blue at column \(x), not the bars")
        }
        let narrow = try #require(ImagePipeline.decode(data as Data, edge: 150, maxWidth: 400))
        #expect((narrow.width, narrow.height) == (200, 150), "only cut where wider")
        let banner = "https://lh3.googleusercontent.com/abc=w1440-h600-p-l90-rj"
        #expect(ImagePipeline.key(banner, 360, maxWidth: 400) != ImagePipeline.key(banner, 360), "a cut is kept apart")
    }

    /// `image`'s colour at column `x` of its top row, as RGBA.
    private func pixel(_ image: CGImage, x: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            context.draw(image, in: CGRect(x: -x, y: 1 - image.height, width: image.width, height: image.height))
        }
        return bytes
    }

    @Test func revalidatesCachedCopyAfterNinetyDaysAndRespectsLowDataMode() throws {
        let url = try #require(URL(string: "https://i.ytimg.com/vi/a/hqdefault.jpg"))
        func response(_ headers: [String: String], status: Int = 200) throws -> HTTPURLResponse {
            try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers))
        }
        let sent = try response(["Date": "Sun, 06 Nov 1994 08:49:37 GMT", "ETag": "\"v1\""])
        let at = Date(timeIntervalSince1970: 784_111_777)
        #expect(!ImagePipeline.isStale(sent, now: at.addingTimeInterval(31 * 24 * 60 * 60)))
        #expect(!ImagePipeline.isStale(sent, now: at.addingTimeInterval(89 * 24 * 60 * 60)))
        #expect(ImagePipeline.isStale(sent, now: at.addingTimeInterval(91 * 24 * 60 * 60)))
        #expect(!ImagePipeline.isStale(try response([:]), now: at.addingTimeInterval(365 * 24 * 60 * 60)), "no date, kept")

        // A 304 without its own Date header still refreshes the cached entry's age and strips 304 framing headers
        let body = Data([1, 2, 3, 4])
        let stale = ImagePipeline.StaleCopy(
            url: url,
            headers: [
                "Date": "Sun, 06 Nov 1994 08:49:37 GMT", "ETag": "\"v1\"",
                "Content-Length": "4", "Content-Type": "image/jpeg",
            ],
            data: body
        )
        let now = at.addingTimeInterval(95 * 24 * 60 * 60)
        let notModified = try response([
            "Content-Length": "0",
            "Transfer-Encoding": "chunked",
            "Content-Encoding": "gzip",
            "Content-Range": "bytes 0-0/4",
            "Cache-Control": "public, max-age=3600",
        ], status: 304)
        let refreshed = try #require(ImagePipeline.refreshedResponse(from: stale, notModified: notModified, now: now))
        let refreshedHTTP = try #require(refreshed.response as? HTTPURLResponse)
        #expect(refreshed.data == body)
        #expect(!ImagePipeline.isStale(refreshedHTTP, now: now.addingTimeInterval(60)))
        #expect(refreshedHTTP.value(forHTTPHeaderField: "ETag") == "\"v1\"")
        #expect(refreshedHTTP.value(forHTTPHeaderField: "Content-Length") == "4", "304 Content-Length: 0 ignored")
        #expect(refreshedHTTP.value(forHTTPHeaderField: "Content-Type") == "image/jpeg")
        #expect(refreshedHTTP.value(forHTTPHeaderField: "Transfer-Encoding") == nil)
        #expect(refreshedHTTP.value(forHTTPHeaderField: "Content-Encoding") == nil)
        #expect(refreshedHTTP.value(forHTTPHeaderField: "Content-Range") == nil)
        #expect(refreshedHTTP.value(forHTTPHeaderField: "Cache-Control") == "public, max-age=3600")

        let speculative = ImagePipeline.request(for: url, prefetch: true)
        let visible = ImagePipeline.request(for: url)
        #expect(!speculative.allowsConstrainedNetworkAccess)
        #expect(!speculative.allowsExpensiveNetworkAccess)
        #expect(visible.allowsConstrainedNetworkAccess)
        #expect(visible.allowsExpensiveNetworkAccess)
        #expect(visible.assumesHTTP3Capable)
    }

    @Test func separatesArtworkPrioritiesAndChecksRedirects() throws {
        #expect(ArtworkPriority.onDemand.priority == URLSessionTask.highPriority)
        #expect(ArtworkPriority.prefetch.priority == URLSessionTask.lowPriority)
        #expect(ArtworkPriority.onDemand.priority > ArtworkPriority.prefetch.priority)

        let allowed = try #require(URL(string: "https://lh3.googleusercontent.com/abc=w240-h240-l80-rj"))
        let blocked = try #require(URL(string: "https://example.com/evil.jpg"))
        let task = HTTP.media.dataTask(with: allowed)
        defer { task.cancel() }
        ArtworkPriority.onDemand.configure(task)
        #expect(task.priority == URLSessionTask.highPriority)
        let active = ArtworkPriority.prefetch
        active.configure(task)
        #expect(task.priority == URLSessionTask.lowPriority)
        active.promote()
        #expect(task.priority == URLSessionTask.highPriority)
        let promoted = ArtworkPriority.prefetch
        promoted.promote()
        promoted.configure(task)
        #expect(task.priority == URLSessionTask.highPriority)

        let kept = HTTP.allowedRedirect(URLRequest(url: allowed), from: task.originalRequest)
        let dropped = HTTP.allowedRedirect(URLRequest(url: blocked), from: task.originalRequest)
        #expect(kept?.url == allowed)
        #expect(dropped == nil, "disallowed redirect host is blocked")
    }

    @Test func parseHTTPDateCoversAllMonthsLeapYearsWeekdaysAndInvalidDates() {
        let valid = [
            "Mon, 01 Jan 2024 00:00:00 GMT",
            "Thu, 29 Feb 2024 23:59:59 GMT",
            "Tue, 29 Feb 2000 12:30:45 GMT",
            "Fri, 15 Mar 2024 08:15:00 GMT",
            "Sat, 30 Apr 2024 09:00:00 GMT",
            "Wed, 01 May 2024 10:00:00 GMT",
            "Sun, 30 Jun 2024 11:00:00 GMT",
            "Mon, 04 Jul 2024 12:00:00 GMT",
            "Thu, 15 Aug 2024 13:00:00 GMT",
            "Sun, 01 Sep 2024 14:00:00 GMT",
            "Thu, 31 Oct 2024 15:00:00 GMT",
            "Sun, 06 Nov 1994 08:49:37 GMT",
            "Tue, 31 Dec 2024 23:59:59 GMT",
        ]
        for text in valid {
            let expected = try? Date(text, strategy: HTTP.date)
            #expect(ImagePipeline.parseHTTPDate(text) == expected, "\(text)")
        }
        let invalid = [
            "XXX, 06 Nov 1994 08:49:37 GMT",
            "Wed, 29 Feb 2023 12:00:00 GMT",
            "Tue, 31 Apr 2024 12:00:00 GMT",
            "Mon, 01 Jan 2024 24:00:00 GMT",
            "not a date",
            "",
        ]
        for text in invalid {
            #expect(ImagePipeline.parseHTTPDate(text) == nil, "\(text)")
        }
    }

    @Test func cachedImagePrefersTheNearestLargerTierThenTheLargestSmaller() throws {
        let pipeline = ImagePipeline()
        let url = "https://lh3.googleusercontent.com/tiers=w120-h120-l80-rj"
        // Widths tell the tiers apart
        func store(_ edge: Int, width: Int) throws {
            pipeline.memory.insert(try image(width, width) { _, _ in (0, 0, 0) }, for: ImagePipeline.key(url, edge))
        }
        #expect(pipeline.cachedImage(for: url, atLeast: ImagePipeline.cardEdge, orSmaller: true) == nil)
        try store(ImagePipeline.smallEdge, width: 1)
        #expect(pipeline.cachedImage(for: url, atLeast: ImagePipeline.cardEdge, orSmaller: false) == nil, "never smaller unless asked")
        #expect(pipeline.cachedImage(for: url, atLeast: ImagePipeline.cardEdge, orSmaller: true)?.width == 1)
        try store(ImagePipeline.playerEdge, width: 3)
        #expect(pipeline.cachedImage(for: url, atLeast: ImagePipeline.cardEdge, orSmaller: true)?.width == 3, "larger beats smaller")
        try store(ImagePipeline.cardEdge, width: 2)
        #expect(pipeline.cachedImage(for: url, atLeast: 300, orSmaller: false)?.width == 2, "snaps to the card tier")
        #expect(pipeline.cachedImage(for: url, atLeast: ImagePipeline.smallEdge, orSmaller: false)?.width == 1)
    }

    @Test func cachedOnDiskRespectsAllowStaleAndCancellationWithoutNetwork() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ytm-cached-stale-\(UUID().uuidString)")
        // Only the dates matter here, and a deferred disk write could outlive the test folder
        let cache = URLCache(memoryCapacity: 8 << 20, diskCapacity: 0, directory: nil)
        let recorder = RequestRecorder()
        let pipeline = ImagePipeline(cache: cache, keptFolder: root.appending(path: "Artwork")) { request, _, _, _ in
            await recorder.record(request)
            throw YTMError(.network, "network disabled in test")
        }

        let staleJPEG = try #require(ImagePipeline.jpeg(image(800, 800) { x, _ in (UInt8(x % 256), 90, 180) }))

        // Stale exact card tier is rejected by default and decoded into memory when allowStale is true
        let exactCover = "https://lh3.googleusercontent.com/staleexact=w120-h120-l80-rj"
        let exactURL = try #require(ImagePipeline.requestURL(exactCover, edge: ImagePipeline.cardEdge))
        let exactResp = try #require(HTTPURLResponse(
            url: exactURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Date": "Sun, 06 Nov 1994 08:49:37 GMT"]
        ))
        cache.storeCachedResponse(
            CachedURLResponse(response: exactResp, data: staleJPEG, userInfo: nil, storagePolicy: .allowed),
            for: URLRequest(url: exactURL)
        )
        #expect(await pipeline.cachedOnDisk(for: exactCover, pixelEdge: ImagePipeline.cardEdge) == nil)
        #expect(pipeline.cachedImage(for: exactCover, pixelEdge: ImagePipeline.cardEdge) == nil)
        let exactDecoded = try #require(await pipeline.cachedOnDisk(for: exactCover, pixelEdge: ImagePipeline.cardEdge, allowStale: true))
        #expect((exactDecoded.width, exactDecoded.height) == (384, 384))
        #expect(pipeline.cachedImage(for: exactCover, pixelEdge: ImagePipeline.cardEdge) != nil)

        // Stale larger player tier probed at smallEdge also honours allowStale and populates memory
        let largerCover = "https://lh3.googleusercontent.com/stalelarger=w120-h120-l80-rj"
        let playerURL = try #require(ImagePipeline.requestURL(largerCover, edge: ImagePipeline.playerEdge))
        let playerResp = try #require(HTTPURLResponse(
            url: playerURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Date": "Sun, 06 Nov 1994 08:49:37 GMT"]
        ))
        cache.storeCachedResponse(
            CachedURLResponse(response: playerResp, data: staleJPEG, userInfo: nil, storagePolicy: .allowed),
            for: URLRequest(url: playerURL)
        )
        #expect(await pipeline.cachedOnDisk(for: largerCover, pixelEdge: ImagePipeline.smallEdge) == nil)
        #expect(pipeline.cachedImage(for: largerCover, pixelEdge: ImagePipeline.smallEdge) == nil)
        let smallDecoded = try #require(await pipeline.cachedOnDisk(for: largerCover, pixelEdge: ImagePipeline.smallEdge, allowStale: true))
        #expect((smallDecoded.width, smallDecoded.height) == (128, 128))
        #expect(pipeline.cachedImage(for: largerCover, pixelEdge: ImagePipeline.smallEdge) != nil)
        #expect(await recorder.requests.isEmpty)

        // Pre-cancelled task returns nil without populating memory
        let uncached = "https://lh3.googleusercontent.com/stalecancel=w120-h120-l80-rj"
        let cancelURL = try #require(ImagePipeline.requestURL(uncached, edge: ImagePipeline.cardEdge))
        let cancelResp = try #require(HTTPURLResponse(
            url: cancelURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Date": "Sun, 06 Nov 1994 08:49:37 GMT"]
        ))
        cache.storeCachedResponse(
            CachedURLResponse(response: cancelResp, data: staleJPEG, userInfo: nil, storagePolicy: .allowed),
            for: URLRequest(url: cancelURL)
        )
        let (gate, openGate) = AsyncStream.makeStream(of: Void.self)
        let cancelled = Task {
            for await _ in gate { break }
            return await pipeline.cachedOnDisk(for: uncached, pixelEdge: ImagePipeline.cardEdge, allowStale: true)
        }
        cancelled.cancel()
        openGate.finish()
        #expect(await cancelled.value == nil)
    }

    @Test func prefetchClampsConcurrencyDeduplicatesVariantsAndSkipsLargerMemory() async throws {
        final class ConcurrencyTracker: Sendable {
            let state = Mutex((active: 0, peak: 0, total: 0))

            func reset() {
                state.withLock { $0 = (0, 0, 0) }
            }

            func enter() {
                state.withLock { s in
                    s.active += 1
                    s.total += 1
                    if s.active > s.peak { s.peak = s.active }
                }
            }

            func leave() {
                state.withLock { $0.active -= 1 }
            }

            func snapshot() -> (active: Int, peak: Int, total: Int) {
                state.withLock(\.self)
            }
        }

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

        // Non-positive widths clamp to 1 so every URL completes sequentially without hanging
        await pipeline.prefetch(urls("zero", count: 3), pixelEdge: ImagePipeline.smallEdge, width: 0)
        #expect(tracker.snapshot().total == 3)
        #expect(tracker.snapshot().peak == 1)

        tracker.reset()
        await pipeline.prefetch(urls("neg", count: 3), pixelEdge: ImagePipeline.smallEdge, width: -5)
        #expect(tracker.snapshot().total == 3)
        #expect(tracker.snapshot().peak == 1)

        // Explicit width caps concurrent loader calls to at most two
        tracker.reset()
        await pipeline.prefetch(urls("two", count: 6), pixelEdge: ImagePipeline.smallEdge, width: 2)
        #expect(tracker.snapshot().total == 6)
        #expect(tracker.snapshot().peak <= 2)

        // Oversized width clamps to the internal maximum of eight
        tracker.reset()
        await pipeline.prefetch(urls("cap", count: 12), pixelEdge: ImagePipeline.smallEdge, width: 64)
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

    @Test func keptIndexStaysInSyncAcrossKeepEmbeddedAndKeepOnlyAndAssumesHTTP3() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ytm-kept-idx-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let keptFolder = root.appending(path: "Artwork")
        let cache = URLCache(memoryCapacity: 0, diskCapacity: 0, directory: nil)
        let jpeg = try #require(ImagePipeline.jpeg(image(128, 128) { _, _ in (30, 120, 210) }))
        let recorder = RequestRecorder()
        let pipeline = ImagePipeline(cache: cache, keptFolder: keptFolder) { request, _, _, _ in
            await recorder.record(request)
            return jpeg
        }

        let keptURL = "https://yt3.ggpht.com/kept=w120-h120-l80-rj"
        let embeddedURL = "https://www.gstatic.com/embedded.jpg"

        // Prime the empty index via a negative lookup first
        #expect(!pipeline.hasKept(keptURL, in: root))
        #expect(!pipeline.hasKept(embeddedURL, in: root))

        // `keep` updates the in-memory index so subsequent reads hit disk with zero extra wire calls
        await pipeline.keep(keptURL, in: root)
        #expect(pipeline.hasKept(keptURL, in: root))
        #expect(await recorder.requests.count == 1)
        #expect(await pipeline.image(for: "https://yt3.ggpht.com/kept=w544-h544-l80-rj", pixelEdge: ImagePipeline.cardEdge) != nil)
        #expect(await recorder.requests.count == 1, "indexed kept artwork serves without network")

        // `keepEmbedded` updates the in-memory index synchronously
        let embedded = pipeline.keepEmbedded(jpeg, for: embeddedURL, in: root)
        #expect(embedded != nil)
        #expect(pipeline.hasKept(embeddedURL, in: root))
        #expect(await pipeline.image(for: embeddedURL, pixelEdge: ImagePipeline.smallEdge) != nil)
        #expect(await recorder.requests.count == 1, "indexed embedded artwork serves without network")

        // `keepOnly` removes swept entries from the in-memory index
        await pipeline.keepOnly([embeddedURL], in: root)
        #expect(!pipeline.hasKept(keptURL, in: root), "swept entry dropped from index")
        #expect(pipeline.hasKept(embeddedURL, in: root), "retained entry stays in index")

        // HTTP/3 assumption covers ggpht.com and gstatic.com as well as ytimg and googleusercontent
        for raw in [
            "https://yt3.ggpht.com/a=w120-h120",
            "https://www.gstatic.com/youtube/media/ytm/images/sbg/liked/544.png",
            "https://lh3.googleusercontent.com/a=w120-h120",
            "https://i.ytimg.com/vi/x/hqdefault.jpg",
        ] {
            let url = try #require(URL(string: raw))
            #expect(ImagePipeline.request(for: url).assumesHTTP3Capable, "\(raw) should assume HTTP/3")
        }
    }

    @Test func keptIndexGenerationGuardRescansOnConcurrentMutationAndEmptyKeepOnlyClears() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ytm-kept-gen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let keptFolder = root.appending(path: "Artwork")
        try FileManager.default.createDirectory(at: keptFolder, withIntermediateDirectories: true)
        let cache = URLCache(memoryCapacity: 0, diskCapacity: 0, directory: nil)
        let jpeg = try #require(ImagePipeline.jpeg(image(64, 64) { _, _ in (40, 80, 160) }))
        let pipeline = ImagePipeline(cache: cache, keptFolder: keptFolder) { _, _, _, _ in jpeg }

        let cover = "https://lh3.googleusercontent.com/race=w120-h120-l80-rj"
        let scans = Mutex(0)
        // A mutation during the initial disk scan bumps generation and forces a fresh scan instead of caching stale data
        let names = pipeline.keptNames(in: keptFolder) { _ in
            let pass = scans.withLock { $0 += 1; return $0 }
            if pass == 1 {
                _ = pipeline.keepEmbedded(jpeg, for: cover, in: root)
                return ["stale-ghost"]
            }
            return ["fresh-entry"]
        }
        let scanCount = scans.withLock(\.self)
        #expect(scanCount == 2)
        #expect(names == ["fresh-entry"], "stale first scan is never kept or unioned")

        // Removing all files externally and calling keepOnly([], in:) clears the cached index to empty
        let file = ImagePipeline.keptFile(cover, in: keptFolder)
        try FileManager.default.removeItem(at: file)
        await pipeline.keepOnly([], in: root)
        #expect(pipeline.keptNames(in: keptFolder).isEmpty)
        #expect(!pipeline.hasKept(cover, in: root))

        // Capacity eviction during a scan still bumps the global generation, preventing an ABA stale commit
        let targetRoot = FileManager.default.temporaryDirectory.appending(path: "ytm-kept-aba-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: targetRoot) }
        let targetFolder = targetRoot.appending(path: "Artwork")
        try FileManager.default.createDirectory(at: targetFolder, withIntermediateDirectories: true)
        let evictionScans = Mutex(0)
        let afterEviction = pipeline.keptNames(in: targetFolder) { _ in
            let pass = evictionScans.withLock { $0 += 1; return $0 }
            if pass == 1 {
                // Touch 9 distinct folders to trigger capacity eviction of `targetFolder` mid-scan
                for index in 0..<9 {
                    let other = root.appending(path: "other-\(index)")
                    _ = pipeline.keptNames(in: other) { _ in [] }
                }
                return ["stale-after-eviction"]
            }
            return ["fresh-after-eviction"]
        }
        let evictionScanCount = evictionScans.withLock(\.self)
        #expect(evictionScanCount == 2)
        #expect(afterEviction == ["fresh-after-eviction"])
    }

    @Test(.timeLimit(.minutes(1))) func corruptJoinedLargerTierEvictsLargerURLAndFallsBackToExactTier() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ytm-tier-fallback-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = URLCache(memoryCapacity: 4 << 20, diskCapacity: 0, directory: nil)
        let goodJPEG = try #require(ImagePipeline.jpeg(image(128, 128) { _, _ in (20, 180, 90) }))
        let cover = "https://lh3.googleusercontent.com/corrupttier=w120-h120-l80-rj"
        let playerURL = try #require(ImagePipeline.requestURL(cover, edge: ImagePipeline.playerEdge))
        let smallURL = try #require(ImagePipeline.requestURL(cover, edge: ImagePipeline.smallEdge))
        let playerHTTP = try #require(HTTPURLResponse(
            url: playerURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "public, max-age=86400"]
        ))
        let recorder = RequestRecorder()
        let (started, markStarted) = AsyncStream<Void>.makeStream()
        let (release, openRelease) = AsyncStream<Void>.makeStream()
        let pipeline = ImagePipeline(cache: cache, keptFolder: root.appending(path: "Artwork")) { request, _, _, activeCache in
            await recorder.record(request)
            if request.url == playerURL {
                let bad = Data("corrupt-large-tier".utf8)
                activeCache.storeCachedResponse(
                    CachedURLResponse(response: playerHTTP, data: bad, userInfo: nil, storagePolicy: .allowed),
                    for: URLRequest(url: playerURL)
                )
                markStarted.yield()
                for await _ in release { break }
                return bad
            }
            return goodJPEG
        }

        let player = Task { await pipeline.image(for: cover, pixelEdge: ImagePipeline.playerEdge) }
        for await _ in started { break }
        let row = Task { await pipeline.image(for: cover, pixelEdge: ImagePipeline.smallEdge) }
        try await waitForArtwork { await pipeline.transfers.waiterCount == 2 }
        openRelease.finish()

        #expect(await player.value == nil)
        let decoded = try #require(await row.value)
        #expect((decoded.width, decoded.height) == (ImagePipeline.smallEdge, ImagePipeline.smallEdge))
        #expect(cache.cachedResponse(for: URLRequest(url: playerURL)) == nil, "corrupt larger tier evicted from cache")
        let urls = await recorder.requests.compactMap(\.url)
        #expect(urls == [playerURL, smallURL], "falls back to exact requested tier after corrupt larger decode")
    }
}
