import Foundation
import os
import YTMCore

/// Swaps music videos for their song versions, which are audio only and have Premium formats, only once the song's
/// own stream is ready, so nothing waits.
struct SongVersionSwapper {
    /// Most videos remembered; past it the cache starts over.
    static let limit = 256

    private enum Lookup {
        case pending
        case known(Track?)
    }

    private var lookups: [String: Lookup] = [:]

    func knownSong(for videoId: String) -> Track? {
        if case .known(let song?) = lookups[videoId] { song } else { nil }
    }

    func isLooking(for videoId: String) -> Bool {
        if case .pending = lookups[videoId] { true } else { false }
    }

    /// False when the lookup is already under way or done.
    mutating func beginLookup(_ videoId: String) -> Bool {
        guard lookups[videoId] == nil else { return false }
        if lookups.count >= Self.limit {
            lookups = lookups.filter { if case .pending = $0.value { true } else { false } }
        }
        lookups[videoId] = .pending
        return true
    }

    /// A failed lookup counts as none, so it is not retried per song.
    mutating func found(_ song: Track?, for videoId: String) {
        lookups[videoId] = .known(song)
    }
}

extension PlayerController {
    /// Returns at once; the queue changes later.
    func swapInSongVersion(_ next: Track) {
        if let song = songVersion(for: next.id) {
            prefetchSongVersion(of: next.id, song)
            return
        }
        // A known song refused here starts no lookup either
        guard songVersions.beginLookup(next.id) else { return }
        let music = music
        Task { [weak self] in
            let result = await Result { try await music.songVersion(of: next) }
            guard let self else { return }
            if case .failure(let error) = result {
                Logger.playback.debug("\(next.id, privacy: .public): could not look for a song version: \(sentence(for: error), privacy: .public)")
            }
            let song = try? result.get()
            songVersions.found(song, for: next.id)
            if let song = songVersion(for: next.id) { prefetchSongVersion(of: next.id, song) }
            // The video is asked where it is sung unless its swap is still on its way.
            prefetchSung()
        }
    }

    private func prefetchSongVersion(of videoId: String, _ song: Track) {
        guard !prefetcher.isPending(song.id) else { return }
        // A song held as a file or download needs no resolve, so it plays from the phone in the video's place
        if prefetcher.has(song.id) || localStream(song.id) != nil {
            putSongVersion(song, for: videoId)
            return
        }
        // Kept only if the swap succeeds: the video may have left the queue, or started playing, meanwhile.
        resolveAhead(song) { $0.putSongVersion(song, for: videoId) }
    }

    /// The video's known song version unless the video was picked by hand or the song is blocked, so the video plays
    func songVersion(for videoId: String) -> Track? {
        guard let song = songVersions.knownSong(for: videoId) else { return nil }
        return swaps(song, for: videoId) ? song : nil
    }

    /// Asked again as a swap lands, as a pick or block may have come meanwhile
    private func swaps(_ song: Track, for videoId: String) -> Bool {
        !isPickedVersion(videoId) && !settings.blocked.has(song)
    }

    /// Never swaps the video while it is playing; drops its prefetched stream.
    @discardableResult
    private func putSongVersion(_ song: Track, for videoId: String) -> Bool {
        guard current?.id != videoId, swaps(song, for: videoId),
              !queue.replace(where: { $0.id == videoId }, with: song).isEmpty else { return false }
        prefetcher.remove(videoId)
        // A held song swaps in before the video resolves, which is then wanted nowhere unless a page may play it
        if prefetcher.guess != videoId { prefetcher.takePending(videoId)?.cancel() }
        Logger.playback.info("\(videoId, privacy: .public): playing its song version, \(song.id, privacy: .public)")
        // The song's lyrics go first, so `prefetchSung` waits for them.
        if let next = queue.peekNext(repeat: repeatMode) { prefetchLyrics(of: next) }
        prefetchSung()
        return true
    }
}
