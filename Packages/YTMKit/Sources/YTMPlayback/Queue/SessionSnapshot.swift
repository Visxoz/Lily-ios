import Foundation
import YTMCore

/// The queue and position kept between launches as session.json.
struct SessionSnapshot: Codable, Equatable, Sendable {
    /// Longest queue kept between launches.
    static let limit = 500

    /// Ties a tiny `session-state.json` delta to this `session.json` queue window, nil on legacy files
    var batch: UUID?
    var queue: [Track]
    var index: Int
    var position: Double
    /// Length of the current song, which feed cards do not carry.
    var duration: Double
    /// Queue entries Smart Shuffle put in.
    var recommended: [Int]
    /// Entries the user queued, nil from older versions
    var queued: [Int]?
    // Keep other people's choices out of YouTube history after relaunch, without saving their identities
    var suggested: [Int]?
    /// The queue's `unshuffledOrder`, nil unshuffled or from older versions
    var unshuffled: [Int]?
    /// The current song's stream, so a play soon after launch needn't ask YouTube again.
    var stream: KeptStream?

    /// Small per-track scalar state written to `session-state.json` while the queue window stays unchanged
    struct State: Codable, Equatable, Sendable {
        var batch: UUID
        var index: Int
        var position: Double
        var duration: Double
        var stream: KeptStream?
    }

    struct KeptStream: Codable, Equatable, Sendable {
        var stream: ResolvedStream
        var resolved: Date
        /// Nil from older versions, whose stream is then asked for again
        var quality: AudioQuality?
    }

    /// All of the queue, or the window around `index` if it is long.
    static func window(count: Int, index: Int) -> Range<Int> {
        guard count > limit else { return 0..<count }
        let start = max(index - limit / 2, 0)
        return start..<min(start + limit, count)
    }

    /// Nil for an empty queue.
    init?(_ queue: Queue<Track>, position: Double, duration: Double) {
        guard let current = queue.currentIndex else { return nil }
        let window = Self.window(count: queue.count, index: current)
        var items: [Track] = []
        items.reserveCapacity(window.count)
        var recommended: [Int] = []
        var queued: [Int] = []
        var suggested: [Int] = []
        for offset in window {
            let entry = queue.entries[offset]
            let relative = offset - window.lowerBound
            items.append(entry.item.unrated)
            if entry.isRecommended { recommended.append(relative) }
            if entry.isQueued { queued.append(relative) }
            if entry.jamOrigin != nil { suggested.append(relative) }
        }
        self.queue = items
        index = current - window.lowerBound
        self.position = position
        self.duration = duration
        self.recommended = recommended
        self.queued = queued
        self.suggested = suggested.isEmpty ? nil : suggested
        unshuffled = queue.unshuffledOrder(in: window)
    }

    /// Nil when session.json is missing, can't be read or names no entry.
    /// Merges `session-state.json` when its batch matches, keeping legacy files without a batch working as before.
    @concurrent
    static func load(from store: FileStore) async -> SessionSnapshot? {
        let (fullData, stateData, ticket) = store.loadSessionData()
        let decoder = JSONDecoder()
        guard let fullData, var snapshot = try? decoder.decode(SessionSnapshot.self, from: fullData) else { return nil }
        if let batch = snapshot.batch {
            store.adoptSessionBatch(batch, ticket: ticket)
            if let stateData,
               let state = try? decoder.decode(State.self, from: stateData),
               state.batch == batch,
               snapshot.queue.indices.contains(state.index) {
                snapshot.index = state.index
                snapshot.position = state.position
                snapshot.duration = state.duration
                snapshot.stream = state.stream
            }
        }
        return snapshot.queue.indices.contains(snapshot.index) ? snapshot : nil
    }

    // Older or untidy saves still get tidied up on the next write.
    fileprivate var hasCanonicalQueue: Bool {
        guard queue.count <= Self.limit, let queued, suggested?.isEmpty != true else { return false }
        func valid(_ indices: [Int]) -> Bool {
            var previous = -1
            for index in indices {
                guard index > previous, index < queue.count else { return false }
                previous = index
            }
            return true
        }
        return valid(recommended) && valid(queued) && valid(suggested ?? [])
    }
}

/// Identifies the last written session so back-to-back saves with no change skip re-encoding
struct SessionSignature: Equatable {
    let queueID: UUID
    let revision: Int
    let contentRevision: Int
    let index: Int
    let currentID: String?
    let position: Double
    let duration: Double
    let streamItag: Int?
    let streamResolvedAt: ContinuousClock.Instant?
    let streamQuality: AudioQuality?
}

/// Identifies the queue window already saved in `session.json` so advances within it only write `session-state.json`
struct SessionQueueSignature: Equatable {
    let queueID: UUID
    let revision: Int
    let contentRevision: Int
    let window: Range<Int>

    init(queue: Queue<Track>, window: Range<Int>) {
        queueID = queue.id
        revision = queue.revision
        contentRevision = queue.contentRevision
        self.window = window
    }

    /// True while the queue is unedited and `index` stays comfortably inside the already-written window
    func matches(_ queue: Queue<Track>, index: Int) -> Bool {
        guard queueID == queue.id, revision == queue.revision, contentRevision == queue.contentRevision,
              window.contains(index) else { return false }
        let count = queue.count
        if count <= SessionSnapshot.limit { return window == 0..<count }
        let margin = SessionSnapshot.limit / 4
        let leftOK = window.lowerBound == 0 || index - window.lowerBound >= margin
        let rightOK = window.upperBound == count || window.upperBound - 1 - index >= margin
        return leftOK && rightOK
    }
}

extension PlayerController {
    /// Debounced, so skipping through songs costs one write.
    func persistSoon() {
        guard jamGuest == nil else { return }
        sessionSaving.schedule { [weak self] in self?.writeSession() }
    }

    /// At once off screen, as iOS may suspend the app before a waiting write
    func persistPause() {
        if downloads.lyrics.onScreen { persistSoon() } else { writeSession() }
    }

    /// Writes the session, history and settings now, as when the app leaves the foreground.
    public func persistSession() {
        if playback.started, isPlaying {
            recorder.flushWatch(.now, paused: false, reporting: reportsToYouTube, onScreen: downloads.lyrics.onScreen)
        }
        sessionSaving.cancel()
        writeSession()
        episodeSaving.flush { saveEpisodes() }
        lyricsPicksSaving.flush { saveLyricsPicks() }
        segmentSaving.flush { saveSegments() }
        songVersionsSaving.flush { saveSongVersions() }
        history.saveNow()
        recorder.addToReplay(plays: 0)
        settings.saveNow()
        downloads.saveIfPending()
        // Last, so in iOS's brief time small writes don't wait on multi-megabyte encodes
        replay.saveNow()
        automixSaving.flush { saveAutomix() }
    }

    /// Where the song shown is, a start still to come counting, 0 once stopped
    var sessionPosition: Double {
        if let castLink { castLink.now }
        else if let resume = playback.resume, resume.id == current?.id { resume.position }
        else if playback.started || playback.itemID != nil { currentTime } else { 0.0 }
    }

    private func sessionSignature(
        index: Int, position: Double, duration: Double, stream: StreamPrefetcher.Prefetched?
    ) -> SessionSignature {
        SessionSignature(
            queueID: queue.id, revision: queue.revision, contentRevision: queue.contentRevision, index: index, currentID: current?.id,
            position: position, duration: duration, streamItag: stream?.stream.itag, streamResolvedAt: stream?.resolvedAt,
            streamQuality: stream == nil ? nil : qualityInForce
        )
    }

    func writeSession() {
        guard jamGuest == nil, !isPlayingStorySoundtrack else { return }
        keepEpisodePosition()
        guard let currentIndex = queue.currentIndex else { return }
        let position = sessionPosition
        // Never the user's file, itag 0, which its list gives again and whose codec an older version may not know, nor
        // a lossless copy, whose address soon lapses
        let kept = current.flatMap { prefetcher.kept($0.id) }.flatMap { $0.stream.itag != 0 && !$0.stream.isLossless ? $0 : nil }
        let signature = sessionSignature(index: currentIndex, position: position, duration: playback.duration, stream: kept)
        let fullFailed = store.didSessionFullFail
        guard signature != lastWrittenSession || fullFailed else { return }
        let keptStream = kept.map {
            SessionSnapshot.KeptStream(
                stream: $0.stream, resolved: .now.addingTimeInterval(-(ContinuousClock.now - $0.resolvedAt).seconds), quality: qualityInForce
            )
        }
        if let held = lastWrittenSessionQueue, !fullFailed, held.signature.matches(queue, index: currentIndex) {
            let state = SessionSnapshot.State(
                batch: held.batch, index: currentIndex - held.signature.window.lowerBound,
                position: position, duration: playback.duration, stream: keptStream
            )
            lastWrittenSession = signature
            store.saveSessionState(state, batch: held.batch)
            return
        }
        guard var snapshot = SessionSnapshot(queue, position: position, duration: playback.duration) else { return }
        let batch = UUID()
        snapshot.batch = batch
        snapshot.stream = keptStream
        let window = SessionSnapshot.window(count: queue.count, index: currentIndex)
        lastWrittenSession = signature
        lastWrittenSessionQueue = (batch, SessionQueueSignature(queue: queue, window: window))
        store.saveSessionFull(snapshot, batch: batch)
    }

    /// Shows the last launch's song, paused, and returns it.
    func restoreSession(_ session: SessionSnapshot?) -> Track? {
        guard let session, current == nil else { return nil }
        let track = session.queue[session.index]
        replaceQueue(with: session.queue, start: session.index, shuffle: false)
        queue.mark(recommended: session.recommended, queued: session.queued ?? [], suggested: session.suggested ?? [])
        if settings.value.shuffle != .off, let order = session.unshuffled { queue.restore(unshuffledOrder: order) }
        // A pause keeps an episode's or long track's place without writing the session
        let position = if EpisodeMemory.keeps(track, length: session.duration) {
            // Sessions from before batches kept a long track's place themselves
            episodes.position(of: track) ?? (session.batch == nil && !track.isEpisode ? session.position : 0)
        } else {
            session.position
        }
        playback.resume = (track.id, position)
        playback.duration = track.duration.map(Double.init) ?? session.duration
        playback.heldPosition = position
        // Wi-Fi until the network reports, then mobile data at another quality drops it
        followQuality()
        var restoredStream: StreamPrefetcher.Prefetched?
        if let saved = session.stream, saved.quality == qualityInForce {
            let age = Duration.seconds(Date.now.timeIntervalSince(saved.resolved))
            // Reuse saved streams for up to 3 hours, skipping future-dated timestamps from a wound-back clock
            if age >= .zero, age < StreamPrefetcher.freshFor {
                let kept = StreamPrefetcher.Prefetched(stream: saved.stream, resolvedAt: .now - age, epoch: prefetcher.epoch)
                if prefetcher.store(track.id, kept) { restoredStream = kept }
            }
        }
        current = track
        // Use the values on disk. An episode's newer place or a corrected length still needs saving.
        lastWrittenSession = nil
        lastWrittenSessionQueue = nil
        if queue.count == session.queue.count, session.hasCanonicalQueue {
            if let batch = session.batch {
                lastWrittenSessionQueue = (batch, SessionQueueSignature(queue: queue, window: 0..<queue.count))
            }
            if session.stream == nil || restoredStream != nil {
                lastWrittenSession = sessionSignature(
                    index: session.index, position: session.position, duration: session.duration, stream: restoredStream
                )
            }
        }
        applySpeed()
        duration = playback.duration
        // Only a moving cover already on the phone, rather than fetch one for a song that may never play.
        nowPlaying?.show(track, duration: duration, animatedArt: animatedArt, fetching: false)
        publishPlayback()
        return track
    }

    /// The rating loads only if none has been set or loaded since `rating`, the rating generation at restore.
    /// Leaves a paused restored track untouched on the wire until the user presses Play.
    func warmUp(_ restored: Track?, rating: UInt64) {
        preparePremium()
        guard let restored, current?.id == restored.id else { return }
        if ratingGeneration == rating { loadRating() }
    }
}
