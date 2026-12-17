import CoreGraphics
import Foundation
import MediaPlayer
import YTMCore
#if canImport(UIKit)
import UIKit
#endif

/// Seam over `MotionArtwork` so lazy and eager moving-art flows can be tested without the network
protocol MotionLoader: Sendable {
    var isSignedInToSpotify: Bool { get async }
    func source(_ shape: MotionShape, for track: Track, fetching: Bool, cellular: Bool) async -> MotionSource?
    func kept(_ source: MotionSource) async -> URL?
    func video(_ source: MotionSource, cellular: Bool) async -> URL?
    func still(_ source: MotionSource, fetching: Bool, cellular: Bool) async -> CGImage?
}

extension MotionArtwork: MotionLoader {}

/// Nonisolated preview and video callbacks shared by iOS Lock Screen artwork and macOS unit tests
struct MotionHandlers: Sendable {
    let lazyRun: UInt64?
    let preview: @Sendable () async -> CGImage?
    let video: @Sendable () async -> URL?
}

private enum TallFetchOutcome: Sendable {
    case still(CGImage?)
    case video(URL?)
}

extension NowPlayingCenter {
    /// Tracks whether Now Playing is on screen, returning true only when hiding cancelled an active eager tall download
    @discardableResult
    func setNowPlayingVisible(_ visible: Bool) -> Bool {
        guard nowPlayingVisible != visible else { return false }
        nowPlayingVisible = visible
        guard !visible, motion != nil, motionTallFetched, player?.motionClip?.file == nil else { return false }
        cancelMotion()
        return true
    }

    /// Cancels an in-flight motion fetch when playback stops or Now Playing hides mid-download
    func cancelMotion() {
        guard motion != nil else { return }
        motion?.cancel()
        motion = nil
        motionLapse?.cancel()
        motionLapse = nil
        motionFor = nil
        motionLocalDone = false
        motionTallFetched = false
        localSources = [:]
        if player?.motionClip?.file == nil { player?.motionClip = nil }
    }

    /// Local clips show at once, while network fetches wait `motionSettleDelay`. Only `.tall` downloads eagerly when
    /// Now Playing is visible, `.square` and hidden `.tall` publish lazy Lock Screen handlers that fetch on demand.
    func showMotion(of track: Track, _ setting: AnimatedArt, fetching: Bool = true, again: Bool = false, deferring: Bool = false) {
        let wanted = setting == .off ? nil : "\(track.id) \(setting)"
        // Nothing wanted always runs, so a cover left up is cleared
        let same = !again && wanted != nil && wanted == motionFor
        let tallUpgrade = fetching && nowPlayingVisible && !motionTallFetched
        guard !same || (fetching && !motionFetched) || tallUpgrade else { return }
        let upgrading = same && motionLocalDone
        // Opening Now Playing on an already-settled song fetches immediately, skips still wait `motionSettleDelay`
        let delay = upgrading && motionFetched ? .zero : motionSettleDelay
        motion?.cancel()
        motion = nil
        motionLapse?.cancel()
        motionLapse = nil
        motionFor = wanted
        motionFetched = fetching
        if !upgrading {
            motionRun += 1
            motionLocalDone = false
            motionTallFetched = false
            motionWanted = [:]
            localSources = [:]
        }
        guard wanted != nil else {
            keepMotion()
            return
        }
        let supported = supportedMotionShapes()
        // On macOS without an override there is no animated Lock Screen artwork, keep tall only on UIKit or tests
        #if !canImport(UIKit)
        guard overrideSupportedShapes != nil else {
            keepMotion()
            return
        }
        #endif
        let run = motionRun
        let cellular = setting == .on
        let willFetch = fetching || deferring
        let shapes: [MotionShape] = [.tall, .square].filter { $0 == .tall || supported.contains($0) }
        // Old clips stay a second at most while this song's are found, so none lingers under the wrong song
        if !upgrading, !motionHandlers.isEmpty || player?.motionClip != nil {
            motionLapse = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled, motionRun == run else { return }
                motionLapse = nil
                keepMotion()
            }
        }
        let passes = if !fetching { [false] } else if upgrading { [true] } else { [false, true] }
        motion = Task { [weak self] in
            var shown = false
            for pass in passes {
                if pass {
                    if delay > .zero { try? await Task.sleep(for: delay) }
                    guard let self, !Task.isCancelled else { return }
                    shown = await runNetworkMotion(for: track, shapes: shapes, supported: supported, cellular: cellular) || shown
                } else {
                    guard let self, !Task.isCancelled else { return }
                    shown = await runLocalMotion(for: track, shapes: shapes, supported: supported, willFetch: willFetch, cellular: cellular)
                    guard !Task.isCancelled else { return }
                    // The local pass has now kept or cleared every old clip
                    motionLocalDone = true
                    motionLapse?.cancel()
                    motionLapse = nil
                }
            }
            guard let self, !Task.isCancelled else { return }
            motion = nil
            // None to be had now, as off Wi-Fi, so asking again runs, misses are remembered for the launch
            guard fetching, !shown, motionFor == wanted else { return }
            motionFor = nil
            motionLocalDone = false
            motionTallFetched = false
            localSources = [:]
        }
    }

    /// Checks only clips already on disk with zero network work
    private func runLocalMotion(
        for track: Track, shapes: [MotionShape], supported: Set<MotionShape>, willFetch: Bool, cellular: Bool
    ) async -> Bool {
        var sources: [MotionShape: MotionSource] = [:]
        for shape in shapes {
            sources[shape] = await motionLoader.source(shape, for: track, fetching: false, cellular: cellular)
        }
        var unsure = false
        if willFetch, nowPlayingVisible, sources[.tall]?.canvas == false {
            unsure = await motionLoader.isSignedInToSpotify
        }
        guard !Task.isCancelled else { return false }
        localSources = sources
        // A Canvas may yet be found, so an Apple cover isn't put up only to be swapped, one already up plays on
        if unsure, player?.motionClip?.id != sources[.tall]?.name { sources[.tall] = nil }
        for (shape, source) in sources { motionWanted[shape] = source.name }
        var dirty = keepMotion(clip: sources[.tall] == nil, publish: false)
        defer { if !Task.isCancelled, dirty { scheduleRepublish() } }

        var shown = false
        for shape in shapes {
            guard let source = sources[shape] else { continue }
            let onLockScreen = !supported.contains(shape) || hasMotion(shape, id: source.name)
            let inNowPlaying = shape != .tall || player?.motionClip.map { $0.id == source.name && $0.file != nil } == true
            if onLockScreen, inNowPlaying {
                shown = true
                continue
            }
            let kept = await motionLoader.kept(source)
            guard !Task.isCancelled else { return shown }
            guard let kept else {
                if shape == .tall, !willFetch || player?.motionClip?.id != source.name { player?.motionClip = nil }
                continue
            }
            let frame = await motionLoader.still(source, fetching: false, cellular: false)
            guard !Task.isCancelled else { return shown }
            if shape == .tall { player?.motionClip = frame.map { MotionClip(id: source.name, file: kept, frame: $0) } }
            guard let frame else { continue }
            shown = true
            guard !onLockScreen else { continue }
            if publishMotion(shape: shape, id: source.name, handlers: Self.keptHandlers(file: kept, frame: frame)) {
                dirty = true
            }
        }
        return shown
    }

    /// Publishes lazy Lock Screen handlers for `.square` (and hidden `.tall`), eagerly fetching `.tall` only when visible
    private func runNetworkMotion(
        for track: Track, shapes: [MotionShape], supported: Set<MotionShape>, cellular: Bool
    ) async -> Bool {
        var shown = false
        var dirty = false
        defer { if !Task.isCancelled, dirty { scheduleRepublish() } }
        if shapes.contains(.tall) {
            if nowPlayingVisible {
                motionTallFetched = true
                let tall = await fetchTallEagerly(for: track, supported: supported, cellular: cellular)
                if tall.published { dirty = true }
                guard !Task.isCancelled else { return shown }
                if tall.shown {
                    shown = true
                } else {
                    // Track eager tall separately from lazy square publication so a later Wi-Fi return can retry
                    motionTallFetched = false
                }
            } else if supported.contains(.tall) {
                let lazy = await publishLazyMotion(shape: .tall, for: track, cellular: cellular)
                if lazy.published { dirty = true }
                if lazy.shown { shown = true }
            }
        }
        guard !Task.isCancelled else { return shown }
        if shapes.contains(.square), supported.contains(.square) {
            // Square clips never show in-app, so Lock Screen downloads them on demand only
            let lazy = await publishLazyMotion(shape: .square, for: track, cellular: cellular)
            guard !Task.isCancelled else { return shown }
            if lazy.published { dirty = true }
            if lazy.shown { shown = true }
        }
        if keepMotion(clip: motionWanted[.tall] == nil, publish: false) { dirty = true }
        return shown
    }

    /// Downloads `.tall` for Now Playing while it is on screen, showing its still first so layout settles early
    private func fetchTallEagerly(for track: Track, supported: Set<MotionShape>, cellular: Bool) async -> (shown: Bool, published: Bool) {
        let source = await motionLoader.source(.tall, for: track, fetching: true, cellular: cellular)
        guard !Task.isCancelled else { return (false, false) }
        guard let source else {
            motionWanted[.tall] = nil
            return (false, keepMotion(clip: true, publish: false))
        }
        motionWanted[.tall] = source.name
        var dirty = keepMotion(clip: false, publish: false)
        let onLockScreen = !supported.contains(.tall) || hasMotion(.tall, id: source.name)
        let inNowPlaying = player?.motionClip.map { $0.id == source.name && $0.file != nil } == true
        if onLockScreen, inNowPlaying { return (true, dirty) }
        let kept = await motionLoader.kept(source)
        guard !Task.isCancelled else { return (false, dirty) }
        let loader = motionLoader
        let first: CGImage?
        let file: URL?
        if let kept {
            first = await loader.still(source, fetching: false, cellular: false)
            guard !Task.isCancelled else { return (false, dirty) }
            player?.motionClip = first.map { MotionClip(id: source.name, file: kept, frame: $0) }
            file = kept
        } else {
            // Race preview still and clip so a fast clip cancels a slow still and extracts frame 0 locally
            var fetchedStill: CGImage?
            var fetchedFile: URL?
            await withTaskGroup(of: TallFetchOutcome.self) { group in
                group.addTask { .still(await loader.still(source, fetching: true, cellular: cellular)) }
                group.addTask { .video(await loader.video(source, cellular: cellular)) }
                for await outcome in group {
                    switch outcome {
                    case .still(let image):
                        fetchedStill = image
                        if fetchedFile == nil, !Task.isCancelled, let image {
                            player?.motionClip = MotionClip(id: source.name, file: nil, frame: image)
                        }
                    case .video(let url):
                        fetchedFile = url
                        group.cancelAll()
                    }
                }
            }
            first = fetchedStill
            file = fetchedFile
        }
        let frame = if let first { first } else if file != nil {
            await loader.still(source, fetching: false, cellular: false)
        } else { nil as CGImage? }
        guard !Task.isCancelled else { return (false, dirty) }
        player?.motionClip = file.flatMap { file in frame.map { MotionClip(id: source.name, file: file, frame: $0) } }
        guard let file, let frame else { return (false, dirty) }
        if !onLockScreen, publishMotion(shape: .tall, id: source.name, handlers: Self.keptHandlers(file: file, frame: frame)) {
            dirty = true
        }
        return (true, dirty)
    }

    /// Publishes a lazy Lock Screen artwork entry with zero eager video or preview-still downloads
    private func publishLazyMotion(shape: MotionShape, for track: Track, cellular: Bool) async -> (shown: Bool, published: Bool) {
        guard !track.isUpload, !track.isEpisode else { return (false, false) }
        let localSource: MotionSource? = if motionLocalDone {
            localSources[shape]
        } else {
            await motionLoader.source(shape, for: track, fetching: false, cellular: cellular)
        }
        guard !Task.isCancelled else { return (false, false) }
        // Defer even the Spotify Canvas API lookup when Now Playing is hidden until Lock Screen actually asks
        let deferCanvas = if shape == .tall && localSource?.canvas != true {
            await motionLoader.isSignedInToSpotify
        } else {
            false
        }
        guard !Task.isCancelled else { return (false, false) }
        let artworkID: String
        let knownSource: MotionSource?
        if deferCanvas {
            artworkID = "\(track.id)-3x4"
            knownSource = nil
        } else if let localSource {
            artworkID = localSource.name
            knownSource = localSource
        } else {
            return (false, false)
        }
        motionWanted[shape] = artworkID
        if hasMotion(shape, id: artworkID) { return (true, false) }
        let run = motionRun
        let id = track.id
        let handlers = Self.lazyHandlers(
            for: track, shape: shape, knownSource: knownSource, cellular: cellular, loader: motionLoader, run: run
        ) { [weak self] in
            await self?.isMotionValid(for: id, run: run) ?? false
        }
        let changed = publishMotion(shape: shape, id: artworkID, handlers: handlers)
        return (true, changed)
    }

    // Songs can share an album clip, but lazy requests belong to the song and sign-in that made them
    private func hasMotion(_ shape: MotionShape, id: String) -> Bool {
        guard let entry = motionHandlers[shape], entry.id == id else { return false }
        return entry.handlers.lazyRun == nil || entry.handlers.lazyRun == motionRun
    }

    private func isMotionValid(for trackID: String, run: UInt64) -> Bool {
        motionRun == run && motionFor != nil && (self.trackID == nil || self.trackID == trackID)
    }

    /// Callers batch the republish themselves, so this only marks the metadata dirty
    private func publishMotion(shape: MotionShape, id: String, handlers: MotionHandlers) -> Bool {
        // Swapping handlers under the same ID would leave the Lock Screen holding the old ones
        guard !hasMotion(shape, id: id) else { return false }
        motionHandlers[shape] = (id, handlers)
        if publishToSystem {
            #if canImport(UIKit)
            guard let key = Self.key(for: shape) else { return false }
            metadata[key] = Self.animatedArtwork(id, handlers: handlers)
            #else
            return false
            #endif
        }
        markMetadataDirty(publish: false)
        return true
    }

    #if canImport(UIKit)
    private static let systemSupportedShapes: Set<MotionShape> = {
        let keys = Set(MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys)
        return Set(motionKeys.filter { keys.contains($0.key) }.map(\.shape))
    }()
    #endif

    private func supportedMotionShapes() -> Set<MotionShape> {
        if let overrideSupportedShapes { return overrideSupportedShapes }
        #if canImport(UIKit)
        return Self.systemSupportedShapes
        #else
        return []
        #endif
    }

    /// Drops the lock screen's clips that aren't this song's, and with `clip`, Now Playing's
    @discardableResult
    private func keepMotion(clip: Bool = true, publish: Bool = true) -> Bool {
        let dropped = motionHandlers.filter { motionWanted[$0.key] != $0.value.id }.keys
        for shape in dropped {
            motionHandlers[shape] = nil
            if let key = Self.key(for: shape) { metadata[key] = nil }
        }
        if !dropped.isEmpty { markMetadataDirty(publish: publish) }
        if clip, let shown = player?.motionClip, shown.id != motionWanted[.tall] { player?.motionClip = nil }
        return !dropped.isEmpty
    }

    nonisolated static func keptHandlers(file: URL, frame: CGImage) -> MotionHandlers {
        MotionHandlers(lazyRun: nil, preview: { frame }, video: { file })
    }

    nonisolated static func lazyHandlers(
        for track: Track, shape: MotionShape, knownSource: MotionSource?, cellular: Bool, loader: any MotionLoader,
        run: UInt64, isValid: @escaping @Sendable () async -> Bool
    ) -> MotionHandlers {
        let resolveSource: @Sendable () async -> MotionSource? = {
            if let knownSource { return knownSource }
            return await loader.source(shape, for: track, fetching: true, cellular: cellular)
        }
        return MotionHandlers(
            lazyRun: run,
            preview: {
                guard await isValid(), let source = await resolveSource() else { return nil }
                // Local still or extracted from kept clip first, else join the clip download and extract frame 0
                var frame = await loader.still(source, fetching: false, cellular: false)
                if frame == nil {
                    guard await isValid(), await loader.video(source, cellular: cellular) != nil else { return nil }
                    frame = await loader.still(source, fetching: false, cellular: false)
                }
                return await isValid() ? frame : nil
            },
            video: {
                guard await isValid(), let source = await resolveSource() else { return nil }
                var file = await loader.kept(source)
                if file == nil {
                    guard await isValid() else { return nil }
                    file = await loader.video(source, cellular: cellular)
                }
                return await isValid() ? file : nil
            }
        )
    }

    private static func key(for shape: MotionShape) -> String? {
        motionKeys.first { $0.shape == shape }?.key
    }

    #if canImport(UIKit)
    /// The phone's full-screen 3:4 first
    static let motionKeys: [(shape: MotionShape, key: String)] = [
        (.tall, MPNowPlayingInfoProperty3x4AnimatedArtwork), (.square, MPNowPlayingInfoProperty1x1AnimatedArtwork),
    ]

    // Nonisolated for the same reason as `artwork(_:)`
    nonisolated private static func animatedArtwork(_ id: String, handlers: MotionHandlers) -> MPMediaItemAnimatedArtwork {
        MPMediaItemAnimatedArtwork(artworkID: id) { _ in
            await handlers.preview().map { UIImage(cgImage: $0) }
        } videoAssetFileURLRequestHandler: { _ in
            await handlers.video()
        }
    }
    #else
    static let motionKeys: [(shape: MotionShape, key: String)] = []
    #endif
}
