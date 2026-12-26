import Foundation
import os
import YTMAudio
import YTMCore

/// Queues the next song in the engine shortly before the current one ends, so it follows without a gap, fades in or
/// is mixed in.
struct GaplessScheduler {
    /// Wall time for the next stream to start downloading and its decoder to open; a blend adds its reach, song time.
    static let leadSeconds = 15.0

    struct Queued {
        let trackID: String
        /// The engine's ID for it, so its events can be told from the current one's.
        let itemID: String
        let prefetched: StreamPrefetcher.Prefetched
    }

    private(set) var queued: Queued?
    /// The engine couldn't open the queued stream, so `unqueue` drops it. Only a flag, as the event may be late for a
    /// song queued since.
    var queuedFailed = false
    /// The song last tried for queueing, so a failure is not retried every tick.
    private(set) var tried: String?
    /// How long a failed try waits for its one more, so a network blip doesn't cost the transition
    var retryAfter = Duration.seconds(5)
    /// When `tried` is due its second try, nil with none owed
    private var retryAt: ContinuousClock.Instant?
    /// `tried` has used up its second try
    private var retried = false
    /// On mobile data a video gets one chance to find its song version just before the engine needs it
    var versionTried: String?
    /// Where the current and next songs are sung, for Automix.
    var sung = SungSpans()

    /// Album tracks in order are often written to run straight on, so are never blended into. Only an album's own
    /// page numbers them, so two of its songs met in a radio, playlist or the library still mix.
    static func inAlbumOrder(_ current: Track?, _ next: Track) -> Bool {
        guard let current, let album = current.album?.id, album == next.album?.id,
              let a = current.trackNumber, let b = next.trackNumber else { return false }
        return a < .max && a + 1 == b
    }

    /// How `next` follows `current` with `setting` as set.
    static func transition(_ setting: Transition, from current: Track?, to next: Track?) -> Transition {
        // Repeat one wants the whole song again, so Automix doesn't mix it into its own start
        guard let next, !inAlbumOrder(current, next), setting != .automix || next.id != current?.id else { return .gapless }
        return setting
    }

    /// In song time, which passes `speed` times as fast as wall time.
    static func lead(_ transition: Transition, speed: Double) -> Double {
        leadSeconds * speed + transition.reach
    }

    /// `stale`: the queued song is no longer next; `due`: the song to queue now, and how it follows.
    func plan(
        position: Double, duration: Double, started: Bool, current: Track?, next: Track?, transition: Transition, speed: Double,
        now: ContinuousClock.Instant = .now
    ) -> (stale: Bool, due: (id: String, transition: Transition)?) {
        let transition = Self.transition(transition, from: current, to: next)
        let stale = queued.map { $0.trackID != next?.id } ?? false
        let nearEnd = started && duration > 0 && duration - position <= Self.lead(transition, speed: speed) && (queued == nil || stale)
        guard nearEnd, let next, tried != next.id || retryAt.map({ now >= $0 }) == true else { return (stale, nil) }
        return (stale, (next.id, transition))
    }

    mutating func forgetTried() {
        tried = nil
        retryAt = nil
    }

    mutating func markTried(_ id: String) {
        if tried != id { retried = false }
        tried = id
        retryAt = nil
    }

    /// The try of `id` failed, so it gets one more after `retryAfter`.
    mutating func failed(_ id: String, at now: ContinuousClock.Instant = .now) {
        guard tried == id, !retried else { return }
        retried = true
        retryAt = now + retryAfter
    }

    mutating func setQueued(_ queued: Queued) {
        self.queued = queued
        queuedFailed = false
    }

    /// The engine's own copy must be dropped separately, with `setNext(nil)`.
    mutating func forget() {
        queued = nil
        queuedFailed = false
        forgetTried()
        versionTried = nil
    }

    /// As `forget`, but hands the stream back to `prefetcher`. Not for a quality change or a Premium retry, which
    /// must drop it.
    mutating func unqueue(into prefetcher: inout StreamPrefetcher) {
        if let queued, !queuedFailed {
            prefetcher.store(queued.trackID, queued.prefetched)
        }
        forget()
    }
}

extension PlayerController {
    /// The audio clock can stay still until the last fraction of a song.
    func queueWhileStalled() {
        guard playback.stalled, playback.started, isPlaying, castLink == nil else { return }
        updateGapless(at: currentTime)
    }

    /// Run every tick while playing; copies nothing until a song is due.
    func updateGapless(at position: Double) {
        guard jamGuest == nil, sleepTimer != .endOfSong else { return }
        let next = queue.peekNext(repeat: repeatMode)
        let setting: Transition = syncingJam ? .gapless : settings.value.transition
        if let next, next.isVideo, downloads.metered, gapless.versionTried != next.id, gapless.tried != next.id,
           playback.started, playback.duration > 0, downloads.online == true, !downloads.constrained, !savingPower {
            // Allow up to three seconds to choose the song without delaying the normal gapless start
            let transition = GaplessScheduler.transition(setting, from: queue.current, to: next)
            let untilDue = playback.duration - position - GaplessScheduler.lead(transition, speed: audio.speed)
            if untilDue > 0, untilDue <= 3 * audio.speed {
                gapless.versionTried = next.id
                if maySwap(next) { swapInSongVersion(next) }
            }
        }
        let plan = gapless.plan(
            position: position, duration: playback.duration, started: playback.started,
            current: queue.current, next: next, transition: setting, speed: audio.speed
        )
        if plan.stale { dropQueuedNext() }
        guard let (nextID, transition) = plan.due, let next else { return }
        gapless.markTried(nextID)
        // Only resolved ahead, as `startCurrent` gives an episode or long track its place and a show its speed
        if startsApart(next) { return resolveAhead(next) }
        // Hand a ready stream straight to the engine, a skip on this turn can take it back
        let ready = localStream(nextID) ?? heldStream(nextID) ?? prefetcher.kept(nextID)
        let guessed = guessedStream(ready)
        if let ready, guessed == nil {
            queueNext(next, transition, .success(ready))
            return
        }
        // A guess still resolving never asks Monochrome, so it's taken over; a real request, which a seek can leave
        // running this late, is joined, and Next can take it over too
        let youtube = guessed ?? pendingGuess(nextID)
        let existing = prefetcher.pendingTask(nextID)
        let task = existing ?? prefetcher.begin(nextID, resolver(for: next, youtube: youtube))
        let (generation, epoch) = (playback.generation, prefetcher.epoch)
        queueing = Task { [weak self] in
            let result = await task.result.map { StreamPrefetcher.Prefetched(stream: $0, resolvedAt: .now, epoch: epoch) }
            guard let self else { return }
            if existing == nil, !prefetcher.finish(nextID, task) { return }
            guard playback.generation == generation, prefetcher.epoch == epoch else { return }
            guard !Task.isCancelled, queue.peekNext(repeat: repeatMode)?.id == nextID else {
                if case .success(let prefetched) = result { prefetcher.store(nextID, prefetched) }
                return
            }
            queueNext(next, transition, result)
        }
    }

    /// Never queued in the engine, so never joined to the song before it
    func startsApart(_ next: Track) -> Bool {
        next.isEpisode || episodes.position(of: next) != nil || queue.current?.isEpisode == true
    }

    private func queueNext(_ next: Track, _ transition: Transition, _ result: Result<StreamPrefetcher.Prefetched, any Error>) {
        do {
            let prefetched = try result.get()
            // Resolved before its lossless copy failed, which is then never queued
            if prefetched.stream.isLossless, Monochrome.misses(next.id) {
                // Tried again on the next tick, which resolves YouTube's stream in time to queue it
                prefetcher.remove(next.id)
                return gapless.forgetTried()
            }
            let item = try audioItem(for: next, stream: prefetched.stream)
            audio.setNext(item, transition, sung: sung(for: transition, next: next.id))
            gapless.setQueued(.init(trackID: next.id, itemID: item.id, prefetched: prefetched))
        } catch {
            Logger.playback.debug("could not queue the next track: \(sentence(for: error), privacy: .public)")
            gapless.failed(next.id)
        }
    }

    /// Keeps the stream for later; the next tick queues the song again, with the settings as they are then.
    func dropQueuedNext() {
        queueing?.cancel()
        // With nothing queued the engine may still be reading the song's end for an Automix that no longer follows
        guard gapless.queued != nil || !isAutomixing(to: queue.peekNext(repeat: repeatMode)) else { return gapless.forget() }
        gapless.unqueue(into: &prefetcher)
        clearEngineNext()
    }

    /// Told Automix still follows, the engine keeps what it has heard of the playing song's end
    func clearEngineNext() {
        audio.setNext(nil, isAutomixing(to: queue.peekNext(repeat: repeatMode)) ? .automix : .gapless, sung: Sung())
    }

    /// The queued song became audible: moves the queue on without loading anything.
    func advanceGapless(to queued: GaplessScheduler.Queued) {
        endPlace()
        guard let track = queue.advance(user: false, repeat: repeatMode), track.id == queued.trackID else {
            // The queue changed under the engine; play what it says now.
            startCurrent(playing: isPlaying)
            return
        }
        playback.generation += 1
        playback.started = true
        playback.failures = 0
        playback.duration = track.seconds > 0 ? track.seconds : (queued.prefetched.stream.duration ?? 0)
        playback.requestedAt = nil
        playback.resume = nil
        playback.reopen = nil
        playback.itemID = queued.itemID
        outgoing = current
        present(track, at: 0)
        recordPlay()
        show(queued.prefetched.stream)
        // As at a first sound, for one not asked about ahead
        fetchSegments(for: track)
        // Kept for previous, a jump back or repeat one, as `play` keeps its song.
        prefetcher.storePlaying(track.id, queued.prefetched)
        updateBuffering()
        publishPlayback()
        extendWithRadioIfEnding()
        prefetchNext()
    }
}

extension Settings {
    /// As set, Automix over a crossfade left on beneath it; `plan` still runs album tracks in order straight on.
    var transition: Transition {
        automix ? .automix : crossfade ? .crossfade(crossfadeSeconds, fadeCurve) : .gapless
    }

    private var fadeCurve: FadeCurve {
        switch crossfadeCurve {
        case .equalPower: .equalPower
        case .linear: .linear
        case .smooth: .smooth
        }
    }
}
