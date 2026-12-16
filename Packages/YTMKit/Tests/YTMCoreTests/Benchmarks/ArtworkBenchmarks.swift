import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import YTMCore

@Suite(.serialized) struct ArtworkBenchmarks {
    private func urls(_ count: Int) -> [String] {
        let stem = String(repeating: "_x9yAa6D8ef", count: 12)
        return (0..<count).map { "https://lh3.googleusercontent.com/\(stem)\($0)=w120-h120-l80-rj" }
    }

    private func cover() throws -> CGImage {
        let edge = 400
        var rng = CoreBench.RNG()
        let pixels = (0..<edge * edge).map { _ in UInt32(truncatingIfNeeded: rng.next()) }
        let data = pixels.withUnsafeBytes { Data($0) }
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try #require(CGDataProvider(data: data as CFData))
        return try #require(CGImage(
            width: edge, height: edge, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: edge * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    @Test func scrollingRows() throws {
        let pipeline = ImagePipeline()
        let hot = urls(24)
        let cold = urls(CoreBench.full ? 1_200 : 48)
        let image = try cover()
        let small = try #require(ImagePipeline.scaleDown(image, edge: ImagePipeline.smallEdge))
        for (index, url) in hot.enumerated() {
            let row = index.isMultiple(of: 2)
            pipeline.memory.insert(row ? small : image, for: ImagePipeline.key(url, row ? ImagePipeline.smallEdge : ImagePipeline.cardEdge))
        }

        // ArtworkImage looks for a placeholder before checking the exact tier in its task
        func scroll(_ urls: [String]) -> UInt64 {
            var hits: UInt64 = 0
            for url in urls {
                if pipeline.cachedImage(for: url, atLeast: ImagePipeline.smallEdge, orSmaller: true) != nil { hits += 1 }
                if pipeline.cachedImage(for: url, pixelEdge: ImagePipeline.smallEdge) != nil { hits += 1 }
            }
            return hits
        }
        CoreBench.run("artwork_scroll_1200", unit: "scroll") { scroll(cold) }
        CoreBench.run("artwork_revisit_24", batch: 100, unit: "viewport") { scroll(hot) }
        #expect(scroll(cold) == 36)
        #expect(scroll(hot) == 36)
    }

    @Test func overlappingPlaybackAndDownloads() async throws {
        let root = URL.temporaryDirectory.appending(path: "ytm-art-bench-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = URLCache(memoryCapacity: 10 << 20, diskCapacity: 0, directory: nil)
        let kept = root.appending(path: "Artwork")
        let jpeg = try #require(ImagePipeline.jpeg(cover()))
        let loads = Mutex(0)
        let ready = Mutex(false)
        let pipeline = ImagePipeline(cache: cache, keptFolder: kept) { request, _, _, cache in
            loads.withLock { $0 += 1 }
            guard let url = request.url else { throw YTMError.blocked }
            if url.lastPathComponent == "absent.jpg" { throw YTMError(status: 404) }
            while !ready.withLock(\.self) { try await Task.sleep(for: .milliseconds(1)) }
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            cache.storeCachedResponse(CachedURLResponse(response: response, data: jpeg), for: request)
            return jpeg
        }

        // Let every caller join before returning bytes, regardless of how busy the test machine is
        func release(_ count: Int) async {
            let deadline = ContinuousClock.now + .seconds(5)
            while await pipeline.transfers.waiterCount < count, ContinuousClock.now < deadline {
                await Task.yield()
            }
            let joined = await pipeline.transfers.waiterCount
            ready.withLock { $0 = true }
            #expect(joined == count)
        }

        let albums = urls(CoreBench.full ? 24 : 1)
        var duplicateBytes = 0
        var savedBytes = 0
        for url in albums {
            ready.withLock { $0 = false }
            async let save: Void = pipeline.keep(url, in: root)
            async let image = pipeline.image(for: url, pixelEdge: ImagePipeline.playerEdge)
            await release(2)
            let art = await image
            await save
            #expect(art?.width == 400)
            let wire = try #require(ImagePipeline.requestURL(url, edge: ImagePipeline.playerEdge))
            duplicateBytes += cache.cachedResponse(for: URLRequest(url: wire))?.data.count ?? 0
            savedBytes += try Data(contentsOf: ImagePipeline.keptFile(url, in: kept)).count
        }
        let albumLoads = loads.withLock(\.self)
        #expect(albumLoads == albums.count)
        #expect(savedBytes == albums.count * jpeg.count)
        #expect(duplicateBytes == 0)

        let fixed = CoreBench.full ? 12 : 1
        for index in 0..<fixed {
            ready.withLock { $0 = false }
            let url = "https://i.ytimg.com/vi/example\(index)/hqdefault.jpg"
            async let row = pipeline.image(for: url, pixelEdge: ImagePipeline.smallEdge)
            async let card = pipeline.image(for: url, pixelEdge: ImagePipeline.cardEdge)
            async let player = pipeline.image(for: url, pixelEdge: ImagePipeline.playerEdge)
            await release(3)
            let widths = await [row?.width, card?.width, player?.width]
            #expect(widths == [128, 384, 400])
        }
        let fixedLoads = loads.withLock(\.self) - albumLoads
        #expect(fixedLoads == fixed)

        let missing = CoreBench.full ? 6 : 1
        for _ in 0..<(CoreBench.full ? 10 : 2) {
            for index in 0..<missing {
                let url = "https://i.ytimg.com/vi/example\(index)/absent.jpg"
                #expect(await pipeline.image(for: url, pixelEdge: ImagePipeline.smallEdge) == nil)
            }
        }
        let failedLoads = loads.withLock(\.self) - albumLoads - fixedLoads
        #expect(failedLoads == missing)
        if CoreBench.full {
            print("[SIZE] artwork | jpeg=\(jpeg.count) | kept=\(savedBytes) | duplicate=\(duplicateBytes)")
            print("[REQUESTS] artwork | album=\(albumLoads) | fixed=\(fixedLoads) | absent=\(failedLoads)")
        }
    }
}
