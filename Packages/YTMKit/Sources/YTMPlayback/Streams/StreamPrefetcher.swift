import Foundation
import os
import YTMCore

/// Streams resolved ahead for the next song, and kept from songs played for previous or repeat. Stream URLs last
/// about six hours, so keeping them for three hours avoids repeat resolves while staying well ahead of expiry.
struct StreamPrefetcher {
    static let freshFor = Duration.seconds(3 * 60 * 60)
    /// A lossless copy whose link named no end, as signed links tend to last minutes
    static let losslessFreshFor = Duration.seconds(5 * 60)
    /// Capped as guesses' streams are kept too
    static let maxKept = 100

    struct Prefetched {
        let stream: ResolvedStream
        let resolvedAt: ContinuousClock.Instant
        /// So `store` can refuse one asked for before a `clear`.
        let epoch: Int
        /// Resolved as a guess, so without asking Monochrome
        var guessed = false

        /// A lossless copy lasts as its signed link does, else a stream for `freshFor`
        func isFresh(at now: ContinuousClock.Instant) -> Bool {
            guard stream.isLossless else { return now - resolvedAt < StreamPrefetcher.freshFor }
            // Room for it to load whole before its link runs out
            if let expiry = stream.losslessExpiry { return expiry.timeIntervalSinceNow > 2 * 60 }
            return now - resolvedAt < StreamPrefetcher.losslessFreshFor
        }
    }

    private var streams: [String: Prefetched] = [:]
    /// The playing song's, kept however old, as a replay of a whole file plays from the cache.
    private var playing: (id: String, prefetched: Prefetched)?
    /// So a song started or queued meanwhile waits on its resolve rather than asking again.
    private var pending: [String: (task: Task<ResolvedStream, any Error>, guess: Bool)] = [:]
    /// Bumped by `clear`, so a stream resolved before it, for the old quality or account, is never kept again.
    private(set) var epoch = 0
    /// A song the user may tap
    var guess: String?

    func has(_ id: String, at now: ContinuousClock.Instant = .now) -> Bool {
        kept(id, at: now) != nil
    }

    func kept(_ id: String, at now: ContinuousClock.Instant = .now) -> Prefetched? {
        streams[id].flatMap { $0.isFresh(at: now) ? $0 : nil }
    }

    mutating func take(_ id: String, at now: ContinuousClock.Instant = .now) -> Prefetched? {
        defer { streams[id] = nil }
        return kept(id, at: now)
    }

    /// Drops stale streams when full, one asked for before a `clear` is not kept, nor is a downloaded file's, as it
    /// may be removed before it plays. Returns whether it was kept.
    @discardableResult
    mutating func store(_ id: String, _ prefetched: Prefetched, at now: ContinuousClock.Instant = .now) -> Bool {
        guard prefetched.epoch == epoch, !prefetched.stream.url.isFileURL else { return false }
        if streams[id] == nil, streams.count >= Self.maxKept {
            streams = streams.filter { $0.value.isFresh(at: now) }
            // Never the playing song's, Previous or a restart would resolve it again
            let playingID = playing?.id
            if streams.count >= Self.maxKept,
               let oldest = streams.lazy.filter({ $0.key != playingID }).min(by: { $0.value.resolvedAt < $1.value.resolvedAt }) {
                streams[oldest.key] = nil
            }
        }
        streams[id] = prefetched
        return true
    }

    /// As `store`, and kept as the playing song's.
    mutating func storePlaying(_ id: String, _ prefetched: Prefetched, at now: ContinuousClock.Instant = .now) {
        playing = store(id, prefetched, at: now) ? (id, prefetched) : nil
    }

    /// The playing song's stream, however old, but a lossless copy past its link
    func held(_ id: String) -> Prefetched? {
        guard let playing, playing.id == id, !playing.prefetched.stream.isLossless || playing.prefetched.isFresh(at: .now) else { return nil }
        return playing.prefetched
    }

    /// Only those kept ahead, never the playing song's
    mutating func dropLossless() {
        streams = streams.filter { !$0.value.stream.isLossless }
    }

    mutating func remove(_ id: String) {
        streams[id] = nil
        if playing?.id == id { playing = nil }
    }

    func isPending(_ id: String) -> Bool {
        pending[id] != nil
    }

    /// Hand the task to `finish` as it lands.
    mutating func begin(
        _ id: String, guess: Bool = false, _ resolve: @escaping @Sendable () async throws -> ResolvedStream
    ) -> Task<ResolvedStream, any Error> {
        let task = Task { try await resolve() }
        pending[id] = (task, guess)
        return task
    }

    /// The caller then keeps the stream; the task's own completion stores nothing.
    mutating func takePending(_ id: String) -> Task<ResolvedStream, any Error>? {
        pending.removeValue(forKey: id)?.task
    }

    /// As `takePending`, but leaves one that isn't a guess in place
    mutating func takePendingGuess(_ id: String) -> Task<ResolvedStream, any Error>? {
        pending[id]?.guess == true ? takePending(id) : nil
    }

    /// Left in place, so its own completion still keeps the stream.
    func pendingTask(_ id: String) -> Task<ResolvedStream, any Error>? {
        pending[id]?.task
    }

    /// False, changing nothing, when the task was taken meanwhile or dropped by `clear`.
    mutating func finish(_ id: String, _ task: Task<ResolvedStream, any Error>) -> Bool {
        guard pending[id]?.task == task else { return false }
        pending[id] = nil
        return true
    }

    mutating func cancelPending(except keepID: String? = nil) {
        for (id, resolve) in pending where id != keepID {
            pending[id] = nil
            resolve.task.cancel()
        }
    }

    mutating func clear() {
        epoch += 1
        streams.removeAll()
        playing = nil
        cancelPending()
    }
}

extension PlayerController {
    /// Cancels any delayed next-track prefetch, in-flight artwork prefetch and song-version lookup
    func cancelPrefetchNext(keepingVersionFor keepID: String? = nil, keepingArtwork art: String? = nil) {
        prefetchPending?.task.cancel()
        prefetchPending = nil
        if artworkPrefetch?.url != art {
            artworkPrefetch?.task.cancel()
            artworkPrefetch = nil
        }
        if keepID == nil || versionLookupID != keepID { cancelVersionLookup() }
        if gapless.versionTried != keepID { gapless.versionTried = nil }
        prefetchDeferredOnPause = false
    }

    /// Smart Shuffle first as it may pick the next, the rest waits for first sound and `prefetchDelay`
    func prefetchNext() {
        defer { queueWhileStalled() }
        if jam?.isHost == true { publishJam(at: currentTime) }
        if let jamGuest, !prepareJamNext(jamGuest) { return }
        if sleepTimer != .endOfSong { topUpSmartShuffle() }
        // A saved pick doesn't need the network, so it still applies when prefetch is off
        var upcoming = queue.peekNext(repeat: repeatMode)
        if playback.started, sleepTimer != .endOfSong, let peeked = upcoming, peeked.id != current?.id {
            upcoming = withPickedVersion(peeked)
        }
        // Every change to what's next comes through here, which the Cast receiver's queue follows
        if castLink != nil { castSync() }
        let preparing = playback.started && mayPrefetchNext && (isPlaying || prefetchDelay <= .zero)
        if upcoming != nil { exhaustedAutoplaySeed = nil }
        // Loading more of the same playlist shouldn't keep putting the next song off
        if preparing, let upcoming, prefetchDelay > .zero, prefetchPending?.id == upcoming.id {
            return prefetchSung()
        }
        let keepVersion = preparing || (isPlaying && gapless.versionTried == upcoming?.id)
        cancelPrefetchNext(keepingVersionFor: keepVersion ? upcoming?.id : nil, keepingArtwork: preparing ? upcoming?.thumbnail : nil)
        guard playback.started, mayPrefetchNext, let upcoming else {
            cancelPrefetchLyrics(except: current?.id)
            prefetchSung()
            return
        }
        if prefetchDelay <= .zero {
            runPrefetchNext()
            return
        }
        guard isPlaying else {
            prefetchDeferredOnPause = true
            prefetchSung()
            return
        }
        let generation = playback.generation
        let delay = prefetchDelay
        let pending = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            prefetchPending = nil
            guard playback.generation == generation, isPlaying else { return }
            runPrefetchNext()
        }
        prefetchPending = (upcoming.id, pending)
        prefetchSung()
    }

    private func runPrefetchNext() {
        defer { prefetchSung() }
        guard playback.started, mayPrefetchNext, let next = queue.peekNext(repeat: repeatMode) else { return }
        if maySwap(next) {
            if let song = songVersion(for: next.id) {
                cancelPrefetchLyrics(except: song.id)
                prefetchSongVersion(of: next, song)
                return
            }
            if !songVersions.hasKnown(for: next.id) {
                // Wait for the song-version lookup before resolving, warming or fetching lyrics and segments for the video
                cancelPrefetchLyrics()
                swapInSongVersion(next)
                return
            }
        }
        prefetchResolvedNext(next)
    }

    /// Fetches lyrics, single-tier player artwork and stream for the confirmed next track
    func prefetchResolvedNext(_ track: Track) {
        guard playback.started, mayPrefetchNext else { return }
        cancelPrefetchLyrics(except: track.id)
        prefetchLyrics(of: track)
        prefetchArtwork(of: track)
        resolveAhead(track)
    }

    /// Fetches only the player tier, as ImagePipeline derives smaller sizes locally at zero wire cost
    func prefetchArtwork(of track: Track) {
        let wanted = !isPlayingStorySoundtrack && mayPrefetchNext ? track.thumbnail : nil
        guard artworkPrefetch?.url != wanted else { return }
        artworkPrefetch?.task.cancel()
        artworkPrefetch = nil
        guard let art = wanted else { return }
        let task = Task { [weak self] in
            await ImagePipeline.shared.prefetchPlayerArtwork(art)
            if !Task.isCancelled { self?.artworkPrefetch = nil }
        }
        artworkPrefetch = (art, task)
    }

    /// `keep` decides once it lands, a `guess` never counts for Premium
    func resolveAhead(
        _ track: Track, guess: Bool = false, onFailure: (@MainActor (PlayerController) -> Void)? = nil,
        keep: @escaping @MainActor (PlayerController) -> Bool = { _ in true }
    ) {
        // Before the guards, as a download needs no resolve but may still have parts to skip
        if !guess {
            // Never the song playing, as on repeat-one, which only its own start judges
            guard track.id == current?.id || isJamSelection(track.id) || !checkAITag(of: track) else { return }
            fetchSegments(for: track)
        }
        // The engine holds the queued song's stream; one that failed to open resolves afresh.
        guard localStream(track.id) == nil, heldStream(track.id) == nil,
              gapless.queued?.trackID != track.id || gapless.queuedFailed else { return }
        let kept = prefetcher.kept(track.id)
        let guessed = guess ? nil : guessedStream(kept)
        if let kept, guessed == nil {
            // A kept stream may have lost its part file since; the engine skips a file cached or open.
            if current?.id != track.id || isStopped { warm(track, kept.stream, guess: guess) }
            return
        }
        guard !prefetcher.isPending(track.id) else { return }
        let task = prefetcher.begin(track.id, guess: guess, resolver(for: track, counting: !guess, lossless: !guess, youtube: guessed))
        Task { [weak self] in
            let result = await task.result
            guard let self else { return }
            // However it ends, a video waiting on this as its song version's stream is then asked where it is sung.
            defer { prefetchSung() }
            guard prefetcher.finish(track.id, task) else { return }
            switch result {
            case .success(let stream):
                // Store before `keep` so `putSongVersion` -> `prefetchLyrics` sees `stream.duration`
                let stored = prefetcher.store(track.id, .init(stream: stream, resolvedAt: .now, epoch: prefetcher.epoch, guessed: guess))
                guard keep(self) else {
                    if stored { prefetcher.remove(track.id) }
                    return
                }
                warm(track, stream, guess: guess)
            case .failure(let error):
                Logger.playback.debug("\(track.id, privacy: .private): could not resolve ahead: \(sentence(for: error), privacy: .public)")
                onFailure?(self)
            }
        }
    }

    /// Playback takes over a pending request, including one started at the gapless deadline
    func streamSource(
        for track: Track, youtube: (@Sendable () async throws -> ResolvedStream)? = nil
    ) -> @Sendable () async throws -> StreamPrefetcher.Prefetched {
        let epoch = prefetcher.epoch
        let guess = pendingGuess(track.id)
        let resolve = if guess == nil, let pending = prefetcher.takePending(track.id) {
            Self.joining(pending)
        } else {
            resolver(for: track, youtube: guess ?? youtube)
        }
        return { .init(stream: try await resolve(), resolvedAt: .now, epoch: epoch) }
    }

    /// As `guessedStream`, for a guess still resolving, taken over so YouTube isn't asked twice
    func pendingGuess(_ id: String) -> (@Sendable () async throws -> ResolvedStream)? {
        guard losslessWanted, let pending = prefetcher.takePendingGuess(id) else { return nil }
        return Self.joining(pending)
    }

    private static func joining(_ pending: Task<ResolvedStream, any Error>) -> @Sendable () async throws -> ResolvedStream {
        { try await withTaskCancellationHandler { try await pending.value } onCancel: { pending.cancel() } }
    }

    /// The playing song's stream, however old, while the engine holds all of it, as on repeat-one or a restart:
    /// of a file partly cached, the rest needs a URL that works.
    func heldStream(_ id: String) -> StreamPrefetcher.Prefetched? {
        id == current?.id && audio.bufferedFraction >= 1 ? prefetcher.held(id) : nil
    }

    /// Only for the song wanted, as one landing late would replace the real one
    func warm(_ track: Track, _ stream: ResolvedStream, guess: Bool = false) {
        let wanted = guess
            ? prefetcher.guess == track.id && mayGuess
            : queue.peekNext(repeat: repeatMode)?.id == track.id || (isStopped && current?.id == track.id)
        // Never a lossless stream left from before Lossless went off; mobile data the system refuses it on
        guard wanted, guess || mayPrefetchNext, !stream.isLossless || settings.value.lossless,
              let item = try? audioItem(for: track, stream: stream)
        else { return }
        audio.warm(item, guess: guess)
    }
}
