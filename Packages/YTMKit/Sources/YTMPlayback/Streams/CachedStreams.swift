import Foundation
import YTMAudio
import YTMCore

/// Songs whole in the play cache play offline whatever their quality, online with no request when kept as asked now
/// or better, else only when YouTube is unreachable
extension PlayerController {
    /// Offline is read as the song resolves, unknown counting as online
    /// A free-stream retry skips the copy, as that may be what failed
    func cachedFallback(
        for videoId: String, quality: AudioQuality, premiumPath: Bool, _ resolve: @escaping @Sendable () async throws -> ResolvedStream
    ) -> @Sendable () async throws -> ResolvedStream {
        let usesCopy = playback.forceFree != videoId
        // Captured here so the closure never hops back to the main actor before resolving
        let (audio, downloads) = (audio, downloads)
        return { [weak audio, weak downloads] in
            let copies = usesCopy ? await Self.cachedStreams(videoId, in: audio) : []
            if downloads?.isOnline == false {
                guard let stream = copies.first else { throw YTMError.offline }
                return stream
            }
            if let stream = copies.first(where: { $0.asked.map { Self.serves($0, quality: quality, premiumPath: premiumPath) } == true }) {
                return stream
            }
            do {
                return try await resolve()
            } catch let error where Downloads.isNetwork(error) {
                guard let stream = copies.first else { throw error }
                return stream
            }
        }
    }

    /// Only host and file parameters, the rest is the phone's address and a short-lived signature
    /// Should the file be gone its refused URL is refreshed as any other
    nonisolated static func record(of stream: ResolvedStream) -> Data? {
        guard var parts = URLComponents(url: stream.url, resolvingAgainstBaseURL: false) else { return nil }
        parts.queryItems = parts.queryItems?.filter { AudioItem.fileParameters.contains($0.name) }
        guard let url = parts.url else { return nil }
        var kept = stream
        kept.url = url
        kept.headers = [:]
        kept.sabr = nil
        return try? JSONEncoder().encode(kept)
    }

    /// A stream that failed to play loses its copy, so that neither plays again nor goes to Downloads until the next one kept
    func dropCopy(of stream: ResolvedStream, _ videoId: String) {
        guard !stream.url.isFileURL else { return }
        audio.removeCachedCopy(DownloadedSong.key(videoId: videoId, itag: stream.itag))
    }

    /// Drops a song saved while playing, never the current one's copy, which may be playing from it
    public func removeSaved(_ track: Track) {
        guard current?.id != track.id else { return }
        for key in downloads.forgetSaved(track.id) { audio.removeCachedCopy(key) }
    }

    /// Non-Premium High and Normal both pick itag 251, so a Normal copy serves free High too
    nonisolated static func serves(_ asked: StreamAsk, quality: AudioQuality, premiumPath: Bool) -> Bool {
        let effective: AudioQuality = !premiumPath && quality == .high ? .normal : quality
        return asked.serves(effective, premiumPath: premiumPath)
    }

    /// The song's copies best first, decoded off the main actor
    @concurrent static func cachedStreams(_ videoId: String, in audio: (any AudioOutput)?) async -> [ResolvedStream] {
        guard let audio else { return [] }
        let decoder = JSONDecoder()
        return await audio.cachedRecords(prefix: "\(videoId)-")
            .compactMap { try? decoder.decode(ResolvedStream.self, from: $0) }
            .sorted { $0.bitrate > $1.bitrate }
    }

    /// First candidate with any decodable cached copy, in one off-main pass with no sorting
    @concurrent static func firstCachedEntry(in candidates: [(entry: Int, id: String)], audio: (any AudioOutput)?) async -> Int? {
        guard let audio else { return nil }
        let decoder = JSONDecoder()
        for candidate in candidates where !Task.isCancelled {
            let records = await audio.cachedRecords(prefix: "\(candidate.id)-")
            if records.contains(where: { (try? decoder.decode(ResolvedStream.self, from: $0)) != nil }) {
                return candidate.entry
            }
        }
        return nil
    }
}
