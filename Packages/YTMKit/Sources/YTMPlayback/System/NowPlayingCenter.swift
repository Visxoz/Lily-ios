import CoreGraphics
import Foundation
import MediaPlayer
import YTMCore
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

@MainActor final class NowPlayingCenter {
    /// Seconds the system's reckoning of the position may drift, as through a stall, before it is told again
    private static let allowedDrift = 1.0

    private lazy var info = MPNowPlayingInfoCenter.default()
    private lazy var commands = MPRemoteCommandCenter.shared()
    let motionLoader: any MotionLoader
    let publishToSystem: Bool
    let overrideSupportedShapes: Set<MotionShape>?
    /// Given the song's tall clip, which Now Playing lays itself out for
    weak var player: PlayerController?
    var metadata: [String: Any] = [:]
    /// The song shown, so artwork arriving for an earlier one is dropped
    var trackID: String?
    private var artwork: Task<Void, Never>?
    /// True once full-size art is already in metadata for this song
    private var artworkLoaded = false
    /// Last published cover, reused across repeats and consecutive tracks on the same album
    private var cachedArtwork: (url: String, edge: Int, loaded: Bool, item: MPMediaItemArtwork)?
    private var showingSkips: Bool?
    private var shownRating: (rating: Rating, enabled: Bool)?
    /// Local sources found in pass 1 for `motionFor`, avoiding duplicate lookups in pass 2
    var localSources: [MotionShape: MotionSource] = [:]
    var motion: Task<Void, Never>?
    /// Drops stale clips after a second if the new song's clips are still loading
    var motionLapse: Task<Void, Never>?
    /// The song and setting whose moving art `metadata` holds or is finding
    var motionFor: String?
    /// Whether `motionFor`'s clips were fetched, not only looked for on the phone, as for a restored song
    var motionFetched = false
    /// True once the local-only pass finished for `motionFor`, so upgrading skips repeating it
    var motionLocalDone = false
    /// True once an eager tall fetch ran for `motionFor` while Now Playing was visible
    var motionTallFetched = false
    /// Whether Now Playing is currently on screen, gating eager tall clip downloads
    var nowPlayingVisible = false
    /// Settle delay before starting eager motion downloads, so rapid skipping downloads nothing
    var motionSettleDelay = Duration.milliseconds(1500)
    /// A song or sign-in change retires lazy requests, opening Now Playing keeps them
    var motionRun: UInt64 = 0
    /// Each lock-screen shape's clip by name, published with its handlers and wanted for the song, so a clip both share plays on
    var motionHandlers: [MotionShape: (id: String, handlers: MotionHandlers)] = [:]
    var motionWanted: [MotionShape: String] = [:]
    var published: (elapsed: Double, rate: Double, at: ContinuousClock.Instant)?
    /// True once `metadata` has changed since the last XPC publish, so `setPlayback` writes it out
    var metadataDirty = false
    /// Counts `nowPlayingInfo` publishes so tests can verify XPC deduplication without talking to MediaPlayer
    var publishCount = 0
    /// Coalesces artwork and motion metadata updates landing in the same run-loop turn
    private var republishTask: Task<Void, Never>?
    /// The system runs the position on at this rate, times stay in the song's own
    var speed = 1.0

    convenience init(player: PlayerController) {
        self.init(player: player, motionLoader: MotionArtwork.shared, supportedShapes: nil, publishToSystem: true)
    }

    init(
        player: PlayerController, motionLoader: any MotionLoader, supportedShapes: Set<MotionShape>? = nil,
        publishToSystem: Bool = false
    ) {
        self.player = player
        self.motionLoader = motionLoader
        overrideSupportedShapes = supportedShapes
        self.publishToSystem = publishToSystem
        guard publishToSystem else { return }
        commands.playCommand.addTarget(on: player) { $0.setPaused(false) }
        commands.pauseCommand.addTarget(on: player) { $0.setPaused(true) }
        commands.togglePlayPauseCommand.addTarget(on: player) { $0.togglePlayPause() }
        commands.nextTrackCommand.addTarget(on: player) { $0.next() }
        commands.previousTrackCommand.addTarget(on: player) { $0.previous() }
        commands.changePlaybackPositionCommand.addTarget(on: player, reading: { ($0 as? MPChangePlaybackPositionCommandEvent)?.positionTime }) {
            $0.seek(to: $1)
        }
        let skips = PlayerController.episodeSkips
        commands.skipBackwardCommand.preferredIntervals = [NSNumber(value: skips.back)]
        commands.skipForwardCommand.preferredIntervals = [NSNumber(value: skips.forward)]
        commands.skipBackwardCommand.addTarget(on: player, reading: { ($0 as? MPSkipIntervalCommandEvent)?.interval }) {
            $0.skip(by: -$1)
        }
        commands.skipForwardCommand.addTarget(on: player, reading: { ($0 as? MPSkipIntervalCommandEvent)?.interval }) {
            $0.skip(by: $1)
        }
        showSkips(false)
        commands.likeCommand.localizedTitle = String(localized: "Like")
        commands.dislikeCommand.localizedTitle = String(localized: "Dislike")
        for (command, rating) in [(commands.likeCommand, Rating.like), (commands.dislikeCommand, .dislike)] {
            command.addTarget(on: player, reading: { ($0 as? MPFeedbackCommandEvent)?.isNegative }) { player, negative in
                if NowPlayingCenter.rates(current: player.rating, asked: rating, negative: negative) { player.rate(rating) }
            }
        }
        setRating(.none, enabled: false)
        commands.changeShuffleModeCommand.addTarget(
            on: player, reading: { ($0 as? MPChangeShuffleModeCommandEvent)?.shuffleType }
        ) { $0.setShuffle(NowPlayingCenter.shuffleMode($1, from: $0.settings.value.shuffle)) }
        commands.changeRepeatModeCommand.addTarget(
            on: player, reading: { ($0 as? MPChangeRepeatModeCommandEvent).flatMap { NowPlayingCenter.repeatMode($0.repeatType) } }
        ) { $0.setRepeat($1) }
        showModes(of: player.settings.value)
    }

    isolated deinit {
        artwork?.cancel()
        motion?.cancel()
        motionLapse?.cancel()
        republishTask?.cancel()
    }

    /// Caps lock-screen artwork to card size in Low Data Mode while reusing any full-size copy already in memory
    func preferredArtworkEdge(requested: Int = ImagePipeline.playerEdge) -> Int {
        player?.downloads.constrained == true ? min(requested, ImagePipeline.cardEdge) : requested
    }

    func show(
        _ track: Track, duration: Double, animatedArt: AnimatedArt, fetching: Bool = true, deferring: Bool = false,
        maxArtworkEdge: Int = ImagePipeline.playerEdge
    ) {
        artwork?.cancel()
        artwork = nil
        republishTask?.cancel()
        republishTask = nil
        artworkLoaded = false
        trackID = track.id
        published = nil
        metadataDirty = true
        var next: [String: Any] = [:]
        next.reserveCapacity(10)
        for (_, key) in Self.motionKeys {
            if let value = metadata[key] { next[key] = value }
        }
        next[MPMediaItemPropertyTitle] = track.title
        next[MPMediaItemPropertyArtist] = track.artistNames
        next[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        next[MPMediaItemPropertyAlbumTitle] = track.album?.name
        metadata = next
        if publishToSystem { showSkips(track.isEpisode) }
        setDuration(duration)
        showMotion(of: track, animatedArt, fetching: fetching, deferring: deferring)
        guard let url = track.thumbnail else { return }
        let targetEdge = preferredArtworkEdge(requested: maxArtworkEdge)
        if let cached = cachedArtwork, cached.url == url, cached.loaded, cached.edge >= targetEdge {
            metadata[MPMediaItemPropertyArtwork] = cached.item
            artworkLoaded = true
            return
        } else if let image = ImagePipeline.shared.cachedImage(for: url, atLeast: targetEdge, orSmaller: false) {
            applyArtwork(image, url: url, edge: targetEdge, publish: false)
            return
        } else if let cached = cachedArtwork, cached.url == url {
            metadata[MPMediaItemPropertyArtwork] = cached.item
        } else if let small = ImagePipeline.shared.cachedImage(for: url, pixelEdge: ImagePipeline.smallEdge) {
            // The row's small copy, scaled up by the system, so the lock screen has artwork while the large one loads
            let item = Self.artwork(small)
            metadata[MPMediaItemPropertyArtwork] = item
            cachedArtwork = (url, ImagePipeline.smallEdge, false, item)
        }
        if fetching { fetchArtwork(for: track, checkCache: false, maxEdge: targetEdge) }
    }

    /// Drops lock screen metadata, artwork and motion tasks when returning to an empty queue
    func clear() {
        artwork?.cancel()
        artwork = nil
        republishTask?.cancel()
        republishTask = nil
        artworkLoaded = false
        motion?.cancel()
        motion = nil
        motionLapse?.cancel()
        motionLapse = nil
        motionRun += 1
        motionFor = nil
        motionFetched = false
        motionLocalDone = false
        motionTallFetched = false
        localSources = [:]
        motionHandlers = [:]
        motionWanted = [:]
        trackID = nil
        metadata = [:]
        published = nil
        metadataDirty = false
        player?.motionClip = nil
        setRating(.none, enabled: false)
        guard publishToSystem else { return }
        info.nowPlayingInfo = nil
        info.playbackState = .stopped
    }

    /// Network passes held back until first sound, so lock-screen art and clips don't race the stream
    func fetchArtworkAndMotion(for track: Track, animatedArt: AnimatedArt) {
        guard trackID == track.id else { return }
        showMotion(of: track, animatedArt, fetching: true)
        fetchArtwork(for: track)
    }

    func fetchArtwork(for track: Track, checkCache: Bool = true, maxEdge: Int = ImagePipeline.playerEdge) {
        guard !artworkLoaded, let url = track.thumbnail else { return }
        let targetEdge = preferredArtworkEdge(requested: maxEdge)
        if checkCache, let image = ImagePipeline.shared.cachedImage(for: url, atLeast: targetEdge, orSmaller: false) {
            applyArtwork(image, url: url, edge: targetEdge, publish: true)
            return
        }
        let id = track.id
        artwork?.cancel()
        artwork = Task { [weak self] in
            guard let image = await ImagePipeline.shared.image(for: url, pixelEdge: targetEdge),
                  let self, !Task.isCancelled, trackID == id else { return }
            applyArtwork(image, url: url, edge: targetEdge, publish: true)
        }
    }

    private func applyArtwork(_ image: CGImage, url: String, edge: Int, publish: Bool) {
        let item = Self.artwork(image)
        metadata[MPMediaItemPropertyArtwork] = item
        cachedArtwork = (url, max(edge, max(image.width, image.height)), true, item)
        artworkLoaded = true
        if publish { markMetadataDirty() }
    }

    func markMetadataDirty(publish: Bool = true) {
        metadataDirty = true
        if publish { scheduleRepublish() }
    }

    /// Coalesces artwork and motion metadata updates landing on the same run-loop turn into one XPC publish
    func scheduleRepublish() {
        guard published != nil, republishTask == nil else { return }
        republishTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            republishTask = nil
            guard metadataDirty, published != nil else { return }
            republish()
        }
    }

    /// A new dictionary restarts the system's reckoning from its elapsed time, which must be brought up to now
    func republish() {
        republishTask?.cancel()
        republishTask = nil
        guard trackID != nil else { return }
        if let published {
            let elapsed = max(reckoned(published), 0)
            metadata[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
            self.published = (elapsed, published.rate, .now)
        }
        metadataDirty = false
        publishCount += 1
        guard publishToSystem else { return }
        info.nowPlayingInfo = metadata
    }

    func setDuration(_ duration: Double) {
        let value: Double? = duration > 0 ? duration : nil
        guard (metadata[MPMediaItemPropertyPlaybackDuration] as? Double) != value else { return }
        metadata[MPMediaItemPropertyPlaybackDuration] = value
        markMetadataDirty()
    }

    /// `playing` sets the play button, `advancing` (not loading or stalled) lets the system run the position on
    func setPlayback(playing: Bool, advancing: Bool, elapsed: Double) {
        guard trackID != nil else { return }
        let rate = advancing ? speed : 0
        let clamped = max(elapsed, 0)
        let state: MPNowPlayingPlaybackState = playing ? .playing : .paused
        if !metadataDirty, let published, published.rate == rate, abs(reckoned(published) - clamped) < 0.1 {
            if publishToSystem, info.playbackState != state { info.playbackState = state }
            return
        }
        republishTask?.cancel()
        republishTask = nil
        metadata[MPNowPlayingInfoPropertyElapsedPlaybackTime] = clamped
        metadata[MPNowPlayingInfoPropertyPlaybackRate] = rate
        published = (clamped, rate, .now)
        metadataDirty = false
        publishCount += 1
        guard publishToSystem else { return }
        info.nowPlayingInfo = metadata
        if info.playbackState != state { info.playbackState = state }
    }

    /// Run each tick, tells the system the position again only when its reckoning has drifted
    func keep(elapsed: Double, advancing: Bool) {
        guard let published else { return }
        if abs(reckoned(published) - elapsed) > Self.allowedDrift || (published.rate > 0) != advancing {
            setPlayback(playing: true, advancing: advancing, elapsed: elapsed)
        }
    }

    private func reckoned(_ published: (elapsed: Double, rate: Double, at: ContinuousClock.Instant)) -> Double {
        published.elapsed + (ContinuousClock.now - published.at).seconds * published.rate
    }

    /// Previous and next off for an episode, so the lock screen shows its skips instead
    private func showSkips(_ episode: Bool) {
        guard showingSkips != episode else { return }
        showingSkips = episode
        commands.skipBackwardCommand.isEnabled = episode
        commands.skipForwardCommand.isEnabled = episode
        commands.previousTrackCommand.isEnabled = !episode
        commands.nextTrackCommand.isEnabled = !episode
    }

    func setRating(_ rating: Rating, enabled: Bool) {
        guard publishToSystem else { return }
        if let shown = shownRating, shown.rating == rating, shown.enabled == enabled { return }
        shownRating = (rating, enabled)
        if commands.likeCommand.isEnabled != enabled { commands.likeCommand.isEnabled = enabled }
        let liked = rating == .like
        if commands.likeCommand.isActive != liked { commands.likeCommand.isActive = liked }
        if commands.dislikeCommand.isEnabled != enabled { commands.dislikeCommand.isEnabled = enabled }
        let disliked = rating == .dislike
        if commands.dislikeCommand.isActive != disliked { commands.dislikeCommand.isActive = disliked }
    }

    /// Set only on a change, as playback publishes often and a shuffled play skips `apply`
    func showModes(of settings: Settings) {
        guard publishToSystem else { return }
        let shuffle = Self.shuffleType(settings.shuffle), repeating = Self.repeatType(settings.repeatMode)
        if commands.changeShuffleModeCommand.currentShuffleType != shuffle {
            commands.changeShuffleModeCommand.currentShuffleType = shuffle
        }
        if commands.changeRepeatModeCommand.currentRepeatType != repeating {
            commands.changeRepeatModeCommand.currentRepeatType = repeating
        }
    }

    /// The system asks to set or clear the rating, and `rate` toggles, so a rating already as asked stays
    nonisolated static func rates(current: Rating, asked: Rating, negative: Bool) -> Bool {
        (current == asked) == negative
    }

    /// Smart Shuffle has no system equivalent, so it shows as shuffling items
    nonisolated static func shuffleType(_ mode: ShuffleMode) -> MPShuffleType {
        mode == .off ? .off : .items
    }

    /// Any shuffle the system asks for keeps Smart Shuffle, only off ends it
    nonisolated static func shuffleMode(_ type: MPShuffleType, from current: ShuffleMode) -> ShuffleMode {
        switch type {
        case .off: .off
        case .items, .collections: current == .off ? .on : current
        @unknown default: current
        }
    }

    nonisolated static func repeatType(_ mode: RepeatMode) -> MPRepeatType {
        switch mode {
        case .off: .off
        case .all: .all
        case .one: .one
        }
    }

    nonisolated static func repeatMode(_ type: MPRepeatType) -> RepeatMode? {
        switch type {
        case .off: .off
        case .all: .all
        case .one: .one
        @unknown default: nil
        }
    }

    // Nonisolated, MediaPlayer asks for the image on its own queue, and a closure made on the main actor would trap
    // there
    nonisolated private static func artwork(_ image: CGImage) -> MPMediaItemArtwork {
        let size = CGSize(width: image.width, height: image.height)
        #if canImport(UIKit)
        return MPMediaItemArtwork(boundsSize: size) { _ in UIImage(cgImage: image) }
        #else
        return MPMediaItemArtwork(boundsSize: size) { _ in NSImage(cgImage: image, size: size) }
        #endif
    }
}

private extension MPRemoteCommand {
    /// The system calls handlers from its own thread, so they hop to the main actor rather than assume it, with the
    /// event's values, not the event
    func addTarget<Value: Sendable>(
        on player: PlayerController, reading read: @escaping @Sendable (MPRemoteCommandEvent) -> Value?,
        _ action: @escaping @MainActor @Sendable (PlayerController, Value) -> Void
    ) {
        addTarget { [weak player] event in
            guard let value = read(event) else { return .commandFailed }
            Task { @MainActor in
                guard let player else { return }
                action(player, value)
            }
            return .success
        }
    }

    func addTarget(on player: PlayerController, _ action: @escaping @MainActor @Sendable (PlayerController) -> Void) {
        addTarget(on: player, reading: { _ in () }) { player, _ in action(player) }
    }
}
