import SwiftUI
import YTMCore

/// Shared Replay story motion timings that honour both Reduce Motion and power saving
nonisolated enum StoryMotion {
    private static let entranceDuration: TimeInterval = 0.48
    private static let entranceBounce: Double = 0.12
    private static let stepDelay: TimeInterval = 0.06
    private static let slideDuration: TimeInterval = 0.36
    static let backdropDuration: TimeInterval = 0.45
    private static let chartDuration: TimeInterval = 0.65
    static let pageDuration: TimeInterval = 7

    /// True whenever motion should skip straight to its settled frame
    static func isInstant(staticExport: Bool, reduceMotion: Bool, savingPower: Bool) -> Bool {
        staticExport || reduceMotion || savingPower
    }

    /// One-shot entrance spring, nil when motion should settle immediately
    static func entrance(step: Int = 0, instant: Bool) -> Animation? {
        instant ? nil : .spring(duration: entranceDuration, bounce: entranceBounce).delay(Double(max(step, 0)) * stepDelay)
    }

    /// Slide transition curve, gentle crossfade under reduced motion or power saving
    static func slideChange(instant: Bool) -> Animation {
        instant ? .easeInOut(duration: 0.16) : .spring(duration: slideDuration, bounce: 0.1)
    }

    /// One-shot chart reveal timing, nil when snapping straight to final paths
    static func chartReveal(instant: Bool) -> Animation? {
        instant ? nil : .easeOut(duration: chartDuration)
    }
}

/// Accumulates active monotonic uptime across pauses so hold-to-pause freezes cleanly in place
final class StoryPhaseClock {
    /// Caps a single frame delta so app suspension never jumps forward
    private static let maxFrameDelta: TimeInterval = 1.0 / 15.0

    private var accumulated: TimeInterval = 0
    private var lastUptime: TimeInterval?
    private var isRunning = false

    func pause(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard isRunning else { return }
        advance(to: uptime)
        isRunning = false
        lastUptime = nil
    }

    func resume(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !isRunning else { return }
        isRunning = true
        lastUptime = uptime
    }

    func elapsed(running: Bool, at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval {
        if !running {
            if isRunning { pause(at: uptime) }
            return accumulated
        }
        if !isRunning {
            resume(at: uptime)
            return accumulated
        }
        advance(to: uptime)
        return accumulated
    }

    func reset() {
        accumulated = 0
        lastUptime = nil
        isRunning = false
    }

    private func advance(to uptime: TimeInterval) {
        guard let previous = lastUptime else {
            lastUptime = uptime
            return
        }
        let delta = uptime - previous
        lastUptime = uptime
        guard delta > 0 else { return }
        accumulated += min(delta, Self.maxFrameDelta)
    }
}

/// Plans single-tier artwork fetches across the story, warms lookahead slides and streams cover wall bitmaps
nonisolated enum StoryArtworkPrefetcher {
    private struct Request: Sendable {
        let url: String
        let canonicalKey: String
        let pixelEdge: Int
    }

    private static let prefetchConcurrency = 4
    private static let exportConcurrency = 4
    private static let coverWallLimit = 16

    /// Story-wide single tier per canonical URL, capped at cardEdge so zero duplicate cross-tier fetches happen
    static func singleTierPlan(for story: ReplayYearStory) -> [String: Int] {
        var tiers: [String: Int] = [:]
        for slide in story.availableSlides {
            for item in story.artworks(for: slide) {
                let capped = min(ImagePipeline.canonicalEdge(for: item.pixelEdge), ImagePipeline.cardEdge)
                if let existing = tiers[item.canonicalKey], existing >= capped { continue }
                tiers[item.canonicalKey] = capped
            }
        }
        return tiers
    }

    /// Warms next slide immediately and debounces two slides ahead, keeping HTTP media free for visible covers
    @concurrent
    static func prefetchWindow(
        story: ReplayYearStory, around index: Int, plan: [String: Int], skip: Bool, online: Bool,
        paletteCache: StoryPaletteCache
    ) async {
        let slides = story.availableSlides
        let nextIndex = max(0, index) + 1
        guard nextIndex < slides.count else { return }
        let nextSlide = slides[nextIndex]

        if !skip, online {
            // Brief yield so the visible slide's high-priority requests claim the media session first
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            await Self.prefetchSlide(nextSlide, story: story, plan: plan)
            guard !Task.isCancelled else { return }
            if let anchor = StorySlidePalette.anchorArtworkURL(for: nextSlide, story: story),
               await paletteCache.colours(for: anchor) == nil {
                let edge = plan[ImagePipeline.canonicalKey(anchor)] ?? ImagePipeline.smallEdge
                await ImagePipeline.shared.prefetch([anchor], pixelEdge: edge, width: 1)
                guard !Task.isCancelled else { return }
            }
        }
        // Always from memory or disk, so offline and constrained warming costs no traffic
        await paletteCache.warm(slide: nextSlide, story: story, plan: plan, online: false)

        let farIndex = nextIndex + 1
        guard !skip, online, farIndex < slides.count, !Task.isCancelled else { return }
        // Wait for the user to settle before warming two slides out, avoiding rapid-tap churn
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        await Self.prefetchSlide(slides[farIndex], story: story, plan: plan)
    }

    /// Synchronous Frame 0 memory hit for Slide 1's single-Canvas cover wall
    static func cachedCoverWallImages(urls: [String]) -> [String: CGImage] {
        var images: [String: CGImage] = [:]
        for item in coverWallRequests(urls) {
            if let image = ImagePipeline.shared.cachedImage(for: item.url, atLeast: item.pixelEdge, orSmaller: false) {
                images[item.canonicalKey] = image
            }
        }
        return images
    }

    /// Streams up to sixteen unique card-tier covers progressively as each resolves, bounded to four concurrent tasks
    static func loadCoverWallImages(
        urls: [String], online: Bool, onImage: @Sendable (String, CGImage) async -> Void
    ) async {
        await streamRequests(coverWallRequests(urls), online: online, onImage: onImage)
    }

    /// Resolves only the active slide's bitmaps for export, checking memory, disk and wire when online
    static func resolveExportImages(
        for slide: ReplayStorySlide, story: ReplayYearStory, plan: [String: Int], online: Bool
    ) async -> [String: CGImage] {
        var images: [String: CGImage] = [:]
        await streamRequests(requests(for: slide, story: story, plan: plan), online: online) { key, image in
            images[key] = image
        }
        return images
    }

    /// Largest tiers first; the pipeline skips anything already in memory, offline artwork or fresh on disk
    private static func prefetchSlide(_ slide: ReplayStorySlide, story: ReplayYearStory, plan: [String: Int]) async {
        var buckets: [Int: [String]] = [:]
        for item in requests(for: slide, story: story, plan: plan) {
            buckets[item.pixelEdge, default: []].append(item.url)
        }
        for (edge, urls) in buckets.sorted(by: { $0.key > $1.key }) {
            guard !Task.isCancelled else { return }
            await ImagePipeline.shared.prefetch(urls, pixelEdge: edge, width: prefetchConcurrency)
        }
    }

    /// Every slide shown comes from `availableSlides`, so the plan holds each of its covers
    private static func requests(
        for slide: ReplayStorySlide, story: ReplayYearStory, plan: [String: Int]
    ) -> [Request] {
        story.artworks(for: slide).compactMap { item in
            plan[item.canonicalKey].map { Request(url: item.url, canonicalKey: item.canonicalKey, pixelEdge: $0) }
        }
    }

    private static func coverWallRequests(_ urls: [String]) -> [Request] {
        var seen = Set<String>()
        var result: [Request] = []
        result.reserveCapacity(min(urls.count, coverWallLimit))
        for url in urls {
            let key = ImagePipeline.canonicalKey(url)
            guard seen.insert(key).inserted else { continue }
            result.append(Request(url: url, canonicalKey: key, pixelEdge: ImagePipeline.cardEdge))
            if result.count >= coverWallLimit { break }
        }
        return result
    }

    private static func streamRequests(
        _ items: [Request], online: Bool, onImage: (String, CGImage) async -> Void
    ) async {
        guard !items.isEmpty else { return }
        var missing: [Request] = []
        for item in items {
            guard !Task.isCancelled else { return }
            if let cached = ImagePipeline.shared.cachedImage(for: item.url, atLeast: item.pixelEdge, orSmaller: false) {
                await onImage(item.canonicalKey, cached)
            } else {
                missing.append(item)
            }
        }
        guard !missing.isEmpty, !Task.isCancelled else { return }
        await withTaskGroup(of: (String, CGImage?).self) { group in
            var next = 0
            var active = 0
            while next < missing.count, !Task.isCancelled {
                if active >= exportConcurrency, let (key, image) = await group.next() {
                    active -= 1
                    if let image, !Task.isCancelled { await onImage(key, image) }
                } else {
                    let item = missing[next]
                    next += 1
                    active += 1
                    group.addTask {
                        let image = await resolveSingleBitmap(url: item.url, pixelEdge: item.pixelEdge, online: online)
                        return (item.canonicalKey, image)
                    }
                }
            }
            for await (key, image) in group {
                if let image, !Task.isCancelled { await onImage(key, image) }
            }
        }
    }

    private static func resolveSingleBitmap(url: String, pixelEdge: Int, online: Bool) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let pipeline = ImagePipeline.shared
        if online {
            return await pipeline.image(for: url, pixelEdge: pixelEdge)
        }
        if let disk = await pipeline.cachedOnDisk(for: url, pixelEdge: pixelEdge, allowStale: true) {
            return disk
        }
        guard pixelEdge > ImagePipeline.smallEdge, !Task.isCancelled else { return nil }
        return await pipeline.cachedOnDisk(for: url, pixelEdge: ImagePipeline.smallEdge, allowStale: true)
    }
}
