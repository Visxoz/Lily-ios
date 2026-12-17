import Foundation
import YTMCore

/// The queue and position kept between launches as session.json.
struct SessionSnapshot: Codable, Equatable, Sendable {
    /// Longest queue kept between launches.
    static let limit = 500

    var queue: [Track]
    var index: Int
    var position: Double
    /// Length of the current song, which feed cards do not carry.
    var duration: Double
    /// Queue entries Smart Shuffle put in.
    var recommended: [Int]
    /// Entries the user queued, nil from older versions
    var queued: [Int]? = nil
    /// The current song's stream, so a play soon after launch needn't ask YouTube again.
    var stream: KeptStream? = nil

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
        for offset in window {
            let entry = queue.entries[offset]
            let relative = offset - window.lowerBound
            items.append(entry.item)
            if entry.isRecommended { recommended.append(relative) }
            if entry.isQueued { queued.append(relative) }
        }
        self.queue = items
        index = current - window.lowerBound
        self.position = position
        self.duration = duration
        self.recommended = recommended
        self.queued = queued
    }

    /// Nil when session.json is missing, can't be read or names no entry.
    @concurrent
    static func load(from store: FileStore) async -> SessionSnapshot? {
        store.load(SessionSnapshot.self, from: .session).flatMap { $0.queue.indices.contains($0.index) ? $0 : nil }
    }
}

/// Identifies the last written session so back-to-back saves with no change skip re-encoding
struct SessionSignature: Equatable {
    let revision: Int
    let contentRevision: Int
    let index: Int
    let currentID: String?
    let position: Double
    let duration: Double
    let streamItag: Int?
    let streamResolvedAt: ContinuousClock.Instant?
}

extension PlayerController {
    /// Debounced, so skipping through songs costs one write.
    func persistSoon() {
        sessionSaving.schedule { [weak self] in self?.writeSession() }
    }

    /// Writes the session, history and settings now, as when the app leaves the foreground.
    public func persistSession() {
        sessionSaving.cancel()
        writeSession()
        episodeSaving.flush { saveEpisodes() }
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
        else if playback.started { audio.currentTime } else { 0.0 }
    }

    func writeSession() {
        guard !isPlayingStorySoundtrack else { return }
        keepEpisodePosition()
        guard let currentIndex = queue.currentIndex else { return }
        let position = sessionPosition
        // Never the user's file, itag 0, which its list gives again and whose codec an older version may not know
        let kept = current.flatMap { prefetcher.kept($0.id) }.flatMap { $0.stream.itag != 0 ? $0 : nil }
        let signature = SessionSignature(
            revision: queue.revision, contentRevision: queue.contentRevision, index: currentIndex, currentID: current?.id,
            position: position, duration: playback.duration,
            streamItag: kept?.stream.itag, streamResolvedAt: kept?.resolvedAt
        )
        guard signature != lastWrittenSession else { return }
        guard var snapshot = SessionSnapshot(queue, position: position, duration: playback.duration) else { return }
        if let kept {
            snapshot.stream = .init(
                stream: kept.stream, resolved: .now.addingTimeInterval(-(ContinuousClock.now - kept.resolvedAt).seconds), quality: qualityInForce
            )
        }
        lastWrittenSession = signature
        store.save(snapshot, to: .session)
    }

    /// Shows the last launch's song, paused, and returns it.
    func restoreSession(_ session: SessionSnapshot?) -> Track? {
        guard let session, current == nil else { return nil }
        let track = session.queue[session.index]
        replaceQueue(with: session.queue, start: session.index, shuffle: false)
        let queued = session.queued ?? []
        if !session.recommended.isEmpty || !queued.isEmpty {
            queue.mark(recommended: session.recommended, queued: queued)
        }
        lastWrittenSession = nil
        // A pause keeps an episode's or long track's place without writing the session
        let position = EpisodeMemory.keeps(track, length: session.duration) ? episodes.position(of: track) ?? 0 : session.position
        playback.resume = (track.id, position)
        playback.duration = track.duration.map(Double.init) ?? session.duration
        playback.heldPosition = position
        // Wi-Fi until the network reports, then mobile data at another quality drops it
        followQuality()
        if let saved = session.stream, saved.quality == qualityInForce {
            let age = Duration.seconds(Date.now.timeIntervalSince(saved.resolved))
            // Reuse saved streams for up to 3 hours, skipping future-dated timestamps from a wound-back clock
            if age >= .zero, age < StreamPrefetcher.freshFor {
                prefetcher.store(track.id, .init(stream: saved.stream, resolvedAt: .now - age, epoch: prefetcher.epoch))
            }
        }
        current = track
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
        if ratingGeneration == rating { loadRating(of: restored.id) }
    }
}
