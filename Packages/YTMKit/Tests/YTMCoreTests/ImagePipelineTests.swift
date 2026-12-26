import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import YTMCore

func seed(_ data: Data, for url: URL, headers: [String: String], in cache: URLCache) throws {
    let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers))
    cache.storeCachedResponse(CachedURLResponse(response: response, data: data), for: URLRequest(url: url))
}

actor ArtworkGate {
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

actor RequestRecorder {
    private(set) var requests: [URLRequest] = []

    func record(_ request: URLRequest) {
        requests.append(request)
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

        // Public banner quantisation rounds up to 64 px steps clamped to [64, 2048]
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
        cache.reset(limit: cost, keeping: ["a"])
        #expect(cache["a"] === small && cache["c"] == nil)
        cache.insert(small, for: "b")
        #expect(cache["a"] == nil && cache["b"] === small)
        cache.reset(limit: cost * 2, keeping: [])
        cache.insert(small, for: "c")
        #expect(cache["b"] === small && cache["c"] === small)
    }

    @Test func keepsOnlyThePlayingSongsArtworkWhileHidden() throws {
        let pipeline = ImagePipeline()
        // Blank, as only its cost counts here.
        func art(_ edge: Int) throws -> CGImage {
            try bitmap(edge, edge, Data(count: edge * edge * 4))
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
        store(next)
        pipeline.setHidden(false)
        #expect(held(playing) && held(next), "the next song's prefetch fits beside it, and growing again drops nothing")
        pipeline.purge(keeping: next)
        #expect(held(next) && !held(playing), "a memory warning keeps only the playing song's")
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

    @Test func revalidatesWithIfModifiedSinceFallback() throws {
        let url = try #require(URL(string: "https://yt3.ggpht.com/avatar=w128-h128-c-l80-rw"))
        let base = ImagePipeline.request(for: url)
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
        try seed(Data("corrupt-bytes".utf8), for: squareURL, headers: ["Cache-Control": "public, max-age=86400"], in: cache)
        let recovered = try #require(await pipeline.image(for: square, pixelEdge: ImagePipeline.smallEdge))
        #expect((recovered.width, recovered.height) == (128, 128))
        let cleared = cacheClearedBeforeLoad.withLock(\.self)
        #expect(cleared, "corrupt entry removed before network reload")

        // Banner path (maxWidth != nil): corrupt fresh entry also recovers on the first load
        let banner = "https://lh3.googleusercontent.com/corruptbanner=w1440-h600-p-l90-rj"
        let bannerURL = try #require(ImagePipeline.requestURL(banner, edge: 128, maxWidth: 256))
        try seed(Data("corrupt-banner".utf8), for: bannerURL, headers: ["Cache-Control": "public, max-age=86400"], in: cache)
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
        let jpeg = try #require(ImagePipeline.jpeg(image(128, 128) { _, _ in (30, 90, 160) }))
        try seed(jpeg, for: coverURL, headers: ["Date": "Sun, 06 Nov 1994 08:49:37 GMT"], in: cache)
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

    @Test func revalidatesCachedCopyAfterNinetyDays() throws {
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
    }

    @Test func separatesArtworkPrioritiesAndChecksRedirects() throws {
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

        let dropped = HTTP.allowedRedirect(URLRequest(url: blocked), from: task.originalRequest)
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
        try seed(staleJPEG, for: exactURL, headers: ["Date": "Sun, 06 Nov 1994 08:49:37 GMT"], in: cache)
        #expect(await pipeline.cachedOnDisk(for: exactCover, pixelEdge: ImagePipeline.cardEdge) == nil)
        #expect(pipeline.cachedImage(for: exactCover, pixelEdge: ImagePipeline.cardEdge) == nil)
        let exactDecoded = try #require(await pipeline.cachedOnDisk(for: exactCover, pixelEdge: ImagePipeline.cardEdge, allowStale: true))
        #expect((exactDecoded.width, exactDecoded.height) == (384, 384))
        #expect(pipeline.cachedImage(for: exactCover, pixelEdge: ImagePipeline.cardEdge) != nil)

        // Stale larger player tier probed at smallEdge also honours allowStale and populates memory
        let largerCover = "https://lh3.googleusercontent.com/stalelarger=w120-h120-l80-rj"
        let playerURL = try #require(ImagePipeline.requestURL(largerCover, edge: ImagePipeline.playerEdge))
        try seed(staleJPEG, for: playerURL, headers: ["Date": "Sun, 06 Nov 1994 08:49:37 GMT"], in: cache)
        #expect(await pipeline.cachedOnDisk(for: largerCover, pixelEdge: ImagePipeline.smallEdge) == nil)
        #expect(pipeline.cachedImage(for: largerCover, pixelEdge: ImagePipeline.smallEdge) == nil)
        let smallDecoded = try #require(await pipeline.cachedOnDisk(for: largerCover, pixelEdge: ImagePipeline.smallEdge, allowStale: true))
        #expect((smallDecoded.width, smallDecoded.height) == (128, 128))
        #expect(pipeline.cachedImage(for: largerCover, pixelEdge: ImagePipeline.smallEdge) != nil)
        #expect(await recorder.requests.isEmpty)

        // Pre-cancelled task returns nil without populating memory
        let uncached = "https://lh3.googleusercontent.com/stalecancel=w120-h120-l80-rj"
        let cancelURL = try #require(ImagePipeline.requestURL(uncached, edge: ImagePipeline.cardEdge))
        try seed(staleJPEG, for: cancelURL, headers: ["Date": "Sun, 06 Nov 1994 08:49:37 GMT"], in: cache)
        let (gate, openGate) = AsyncStream.makeStream(of: Void.self)
        let cancelled = Task {
            for await _ in gate { break }
            return await pipeline.cachedOnDisk(for: uncached, pixelEdge: ImagePipeline.cardEdge, allowStale: true)
        }
        cancelled.cancel()
        openGate.finish()
        #expect(await cancelled.value == nil)
    }

    @Test(.timeLimit(.minutes(1))) func corruptJoinedLargerTierEvictsLargerURLAndFallsBackToExactTier() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ytm-tier-fallback-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = URLCache(memoryCapacity: 4 << 20, diskCapacity: 0, directory: nil)
        let goodJPEG = try #require(ImagePipeline.jpeg(image(128, 128) { _, _ in (20, 180, 90) }))
        let cover = "https://lh3.googleusercontent.com/corrupttier=w120-h120-l80-rj"
        let playerURL = try #require(ImagePipeline.requestURL(cover, edge: ImagePipeline.playerEdge))
        let smallURL = try #require(ImagePipeline.requestURL(cover, edge: ImagePipeline.smallEdge))
        let recorder = RequestRecorder()
        let (started, markStarted) = AsyncStream<Void>.makeStream()
        let (release, openRelease) = AsyncStream<Void>.makeStream()
        let pipeline = ImagePipeline(cache: cache, keptFolder: root.appending(path: "Artwork")) { request, _, _, activeCache in
            await recorder.record(request)
            if request.url == playerURL {
                let bad = Data("corrupt-large-tier".utf8)
                try seed(bad, for: playerURL, headers: ["Cache-Control": "public, max-age=86400"], in: activeCache)
                markStarted.yield()
                for await _ in release { break }
                return bad
            }
            return goodJPEG
        }

        let player = Task { await pipeline.image(for: cover, pixelEdge: ImagePipeline.playerEdge) }
        for await _ in started { break }
        let row = Task { await pipeline.image(for: cover, pixelEdge: ImagePipeline.smallEdge) }
        try await waitFor { await pipeline.transfers.waiterCount == 2 }
        openRelease.finish()

        #expect(await player.value == nil)
        let decoded = try #require(await row.value)
        #expect((decoded.width, decoded.height) == (ImagePipeline.smallEdge, ImagePipeline.smallEdge))
        #expect(cache.cachedResponse(for: URLRequest(url: playerURL)) == nil, "corrupt larger tier evicted from cache")
        let urls = await recorder.requests.compactMap(\.url)
        #expect(urls == [playerURL, smallURL], "falls back to exact requested tier after corrupt larger decode")
    }
}
