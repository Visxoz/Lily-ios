import Foundation
import os
import YTMCore

/// Swaps music videos for their song versions, which are audio only and have Premium formats, only once the song's
/// own stream is ready, so nothing waits. Known lookups persist in Caches as a bounded LRU so swaps survive launches.
struct SongVersionSwapper {
    /// Most videos remembered, least recently used finished entries evicted past it
    static let limit = 512

    struct PersistedEntry: Codable, Sendable {
        let song: Track?
        var used: Date
    }

    private var known = LRUCache<String, PersistedEntry>(limit: limit)
    private var pending: Set<String> = []

    func knownSong(for videoId: String) -> Track? {
        known.peek(videoId)?.song
    }

    /// True once a lookup for `videoId` has completed, whether a song version existed or not
    func hasKnown(for videoId: String) -> Bool {
        known.peek(videoId) != nil
    }

    func isLooking(for videoId: String) -> Bool {
        pending.contains(videoId)
    }

    /// Touches a finished entry on hit so hot swaps stay ahead of eviction
    mutating func touch(_ videoId: String, now: Date = .now) {
        _ = touchingSong(for: videoId, now: now)
    }

    /// Returns the known song version while touching its LRU slot in one lookup
    mutating func touchingSong(for videoId: String, now: Date = .now) -> Track? {
        guard var entry = known.value(for: videoId) else { return nil }
        entry.used = now
        known.set(entry, for: videoId)
        return entry.song
    }

    /// False when the lookup is already under way or done
    mutating func beginLookup(_ videoId: String) -> Bool {
        guard known.peek(videoId) == nil, !pending.contains(videoId) else { return false }
        evictIfNeeded()
        pending.insert(videoId)
        return true
    }

    /// Clears an unfinished lookup, as on cancellation or a transient network failure, so it can run again later
    mutating func cancelLookup(_ videoId: String) {
        pending.remove(videoId)
    }

    /// Records a completed lookup, `nil` meaning YouTube genuinely had no matching song version
    mutating func found(_ song: Track?, for videoId: String, now: Date = .now) {
        pending.remove(videoId)
        if known.peek(videoId) == nil { evictIfNeeded() }
        known.set(PersistedEntry(song: song?.unrated, used: now), for: videoId)
    }

    /// Snapshot of finished entries ready to write to Caches
    var persisted: [String: PersistedEntry] {
        var snapshot: [String: PersistedEntry] = [:]
        snapshot.reserveCapacity(known.count)
        for id in known.keys {
            if let entry = known.peek(id) { snapshot[id] = entry }
        }
        return snapshot
    }

    /// Merges disk entries under anything already looked up this launch, keeping the newest up to `limit`
    mutating func mergeLoaded(_ loaded: [String: PersistedEntry]) {
        let existing = known.keys.compactMap { id in known.peek(id).map { (id, $0) } }
        let room = max(0, Self.limit - pending.count - existing.count)
        guard room > 0 else { return }
        let fresh = loaded
            .filter { known.peek($0.key) == nil && !pending.contains($0.key) }
            .sorted { $0.value.used < $1.value.used }
            .suffix(room)
        for (id, entry) in fresh {
            known.set(entry, for: id)
        }
        // Keep entries resolved this launch ahead of restored ones in LRU order
        for (id, entry) in existing {
            known.set(entry, for: id)
        }
    }

    private mutating func evictIfNeeded() {
        while known.count + pending.count >= Self.limit, let oldest = known.oldestKey {
            known.remove(oldest)
        }
    }
}

extension PlayerController {
    /// Cancels any in-flight video-to-song lookup and clears its pending mark
    func cancelVersionLookup() {
        versionLookupGeneration += 1
        versionLookup?.cancel()
        versionLookup = nil
        if let id = versionLookupID {
            versionLookupID = nil
            songVersions.cancelLookup(id)
        }
    }

    /// Looks up the song version first, falling back to prefetching the video only if no song version replaces it
    func swapInSongVersion(_ next: Track) {
        if let song = songVersion(for: next.id) {
            prefetchSongVersion(of: next, song)
            return
        }
        if versionLookupID == next.id, versionLookup != nil { return }
        guard !songVersions.hasKnown(for: next.id) else { return }
        cancelVersionLookup()
        // A known song refused here starts no lookup either
        guard songVersions.beginLookup(next.id) else { return }
        versionLookupGeneration += 1
        let generation = versionLookupGeneration
        versionLookupID = next.id
        let music = music
        versionLookup = Task { [weak self] in
            let result = await Result { try await music.songVersion(of: next) }
            guard let self else { return }
            let isCurrent = versionLookupGeneration == generation
            if isCurrent {
                versionLookup = nil
                versionLookupID = nil
            }
            guard !Task.isCancelled, isCurrent else {
                if versionLookupID != next.id { songVersions.cancelLookup(next.id) }
                return
            }
            switch result {
            case .success(let song):
                songVersions.found(song, for: next.id)
                saveSongVersionsSoon()
                if current?.id != next.id, let song = songVersion(for: next.id) {
                    prefetchSongVersion(of: next, song)
                } else if queue.peekNext(repeat: repeatMode)?.id == next.id {
                    prefetchResolvedNext(next)
                }
            case .failure(let error):
                // Transient offline or network errors aren't cached as negative so a retry can find the song later
                songVersions.cancelLookup(next.id)
                Logger.playback.debug("\(next.id, privacy: .private): could not look for a song version: \(sentence(for: error), privacy: .public)")
                if queue.peekNext(repeat: repeatMode)?.id == next.id {
                    prefetchResolvedNext(next)
                }
            }
            // The video is asked where it is sung unless its swap is still on its way
            prefetchSung()
        }
    }

    func prefetchSongVersion(of video: Track, _ song: Track) {
        // Starts the song's lookup with the video's ID attached, so a yes takes the video out too
        guard !checkAITag(of: video) else { return }
        // A song held in memory, on disk or as a download needs no resolve, so it plays in the video's place at once
        if prefetcher.has(song.id) || localStream(song.id) != nil || heldStream(song.id) != nil {
            if putSongVersion(song, for: video.id), let kept = prefetcher.kept(song.id) {
                warm(song, kept.stream)
            }
            return
        }
        // Join an in-flight resolve (such as from warmGuess) so the swap or video fallback still runs once it lands
        if let pending = prefetcher.pendingTask(song.id) {
            let epoch = prefetcher.epoch
            Task { [weak self] in
                let result = await pending.result
                guard let self else { return }
                defer { prefetchSung() }
                guard prefetcher.epoch == epoch else { return }
                switch result {
                case .success(let stream):
                    let stored = prefetcher.kept(song.id) == nil
                        && prefetcher.store(song.id, .init(stream: stream, resolvedAt: .now, epoch: epoch))
                    if putSongVersion(song, for: video.id) {
                        warm(song, stream)
                    } else if stored, prefetcher.guess != song.id {
                        prefetcher.remove(song.id)
                    }
                case .failure(is CancellationError):
                    if queue.peekNext(repeat: repeatMode)?.id == video.id, mayPrefetchNext {
                        prefetchSongVersion(of: video, song)
                    }
                case .failure:
                    fallbackToVideo(video)
                }
            }
            return
        }
        // Kept only if the swap succeeds, falling back to the video if the song version's stream fails
        resolveAhead(song, onFailure: { $0.fallbackToVideo(video) }) { $0.putSongVersion(song, for: video.id) }
    }

    private func fallbackToVideo(_ video: Track) {
        guard queue.peekNext(repeat: repeatMode)?.id == video.id else { return }
        prefetchResolvedNext(video)
    }

    /// A video picked by hand, downloaded or playing stays as is
    func maySwap(_ video: Track) -> Bool {
        jamGuest == nil && video.isVideo && video.id != current?.id && !isPickedVersion(video.id) && localStream(video.id) == nil
    }

    /// The video's known song version unless the video was picked by hand or the song is blocked, so the video plays
    func songVersion(for videoId: String) -> Track? {
        guard jamGuest == nil, let song = songVersions.touchingSong(for: videoId) else { return nil }
        return swaps(song, for: videoId) ? song : nil
    }

    /// Asked again as a swap lands, as a pick or block may have come meanwhile
    private func swaps(_ song: Track, for videoId: String) -> Bool {
        jamGuest == nil && !isPickedVersion(videoId) && !settings.blocked.has(song)
            && !(settings.value.blockAI && isJamSelection(videoId))
    }

    /// Never swaps the video while it is playing, drops its prefetched stream
    @discardableResult
    private func putSongVersion(_ song: Track, for videoId: String) -> Bool {
        guard current?.id != videoId, swaps(song, for: videoId) else { return false }
        guard !queue.replace(where: { $0.id == videoId }, with: song).isEmpty else { return false }
        prefetcher.remove(videoId)
        // A held song swaps in before the video resolves, which is then wanted nowhere unless a page may play it
        if prefetcher.guess != videoId { prefetcher.takePending(videoId)?.cancel() }
        Logger.playback.info("\(videoId, privacy: .private): playing its song version, \(song.id, privacy: .private)")
        // The song's lyrics go first, so `prefetchSung` waits for them.
        if mayPrefetchNext, let next = queue.peekNext(repeat: repeatMode) {
            prefetchLyrics(of: next)
            prefetchArtwork(of: next)
        }
        prefetchSung()
        return true
    }

    private nonisolated static let songVersionsQueue = JSONFileQueue(label: "Lily.SongVersionSwapper")

    func loadSongVersions() async {
        let loaded = await Self.songVersionsQueue.load(
            songVersionsFile, as: [String: Readable<SongVersionSwapper.PersistedEntry>].self
        ) { $0.compactMapValues(\.value) }
        songVersions.mergeLoaded(loaded ?? [:])
    }

    func saveSongVersionsSoon() {
        songVersionsSaving.schedule { [weak self] in self?.saveSongVersions() }
    }

    func saveSongVersions() {
        songVersionsSaving.cancel()
        Self.songVersionsQueue.save(songVersions.persisted, to: songVersionsFile)
    }
}
