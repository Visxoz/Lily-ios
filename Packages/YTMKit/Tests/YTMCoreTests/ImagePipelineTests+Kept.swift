import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import YTMCore

extension ImagePipelineTests {
    @Test func reusesLargerDiskAndKeptVariantsWithZeroNetworkRequests() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ytm-art-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func diskCache() -> URLCache {
            URLCache(memoryCapacity: 0, diskCapacity: 16 << 20, directory: root.appending(path: "cache"))
        }
        let cover = "https://lh3.googleusercontent.com/reuse=w120-h120-l80-rj"
        let largeURL = try #require(ImagePipeline.requestURL(cover, edge: ImagePipeline.playerEdge))
        let largeJPEG = try #require(ImagePipeline.jpeg(image(800, 800) { x, _ in (UInt8(x % 256), 40, 200) }))
        let request = URLRequest(url: largeURL)
        try seed(largeJPEG, for: largeURL, headers: ["Cache-Control": "public, max-age=86400"], in: diskCache())
        // Read through a new cache so the test waits for URLCache's background write
        let cache = diskCache()
        try await waitFor { cache.cachedResponse(for: request)?.data == largeJPEG }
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
        // A new pipeline, as this one listed the folder before the legacy file landed
        let relaunched = ImagePipeline(cache: cache, keptFolder: keptFolder)
        #expect(await relaunched.cachedOnDisk(for: legacyURL, pixelEdge: ImagePipeline.cardEdge) != nil)
        await pipeline.keepOnly([legacyURL], in: root)
        #expect(FileManager.default.fileExists(atPath: canonicalFile.path(percentEncoded: false)), "legacy file migrated to canonical")
        #expect(!FileManager.default.fileExists(atPath: legacyFile.path(percentEncoded: false)))
        #expect(pipeline.hasKept("https://lh3.googleusercontent.com/legacy=w544-h544-l80-rj", in: root))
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
        try await waitFor { await pipeline.transfers.waiterCount >= 2 }
        #expect(task.priority == URLSessionTask.highPriority)
        #expect(ArtworkPriority.save.priority == URLSessionTask.lowPriority, "only this save was promoted")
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
        #expect(try Data(contentsOf: ImagePipeline.hashedFile(Thumbnail.canonicalKey(cover), in: folder)) == jpeg)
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
        #expect(try Data(contentsOf: ImagePipeline.hashedFile(Thumbnail.canonicalKey(cover), in: folder)) == good)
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
        let settled = try Data(contentsOf: ImagePipeline.hashedFile("https://example.com/disallowed.jpg", in: folder.appending(path: "Artwork")))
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
        let apple = try #require(URL(string: "https://is1-ssl.mzstatic.com/preview.webp"))
        #expect(!ImagePipeline.request(for: apple).assumesHTTP3Capable)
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
        let file = ImagePipeline.hashedFile(Thumbnail.canonicalKey(cover), in: keptFolder)
        try FileManager.default.removeItem(at: file)
        await pipeline.keepOnly([], in: root)
        #expect(pipeline.keptNames(in: keptFolder).isEmpty)
        #expect(!pipeline.hasKept(cover, in: root))
    }
}
