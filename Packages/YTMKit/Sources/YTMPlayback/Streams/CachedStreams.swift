import Foundation
import YTMAudio
import YTMCore

/// Songs whole in the play cache play offline whatever their quality, online only when YouTube is unreachable
extension PlayerController {
    /// Offline is read as the song resolves, unknown counting as online
    /// A free-stream retry skips the copy, as that may be what failed
    func cachedFallback(
        for videoId: String, _ resolve: @escaping @Sendable () async throws -> ResolvedStream
    ) -> @Sendable () async throws -> ResolvedStream {
        let usesCopy = playback.forceFree != videoId
        return { [weak self] in
            if await self?.downloads.online == false {
                guard usesCopy, let stream = await self?.cachedStream(videoId) else { throw YTMError.offline }
                return stream
            }
            do {
                return try await resolve()
            } catch let error where usesCopy && Downloads.isNetwork(error) {
                guard let stream = await self?.cachedStream(videoId) else { throw error }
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
        return try? JSONEncoder().encode(kept)
    }

    /// A stream that failed to play loses its copy, so that neither plays again nor goes to Downloads until the next one kept
    func dropCopy(of stream: ResolvedStream, _ videoId: String) {
        guard !stream.url.isFileURL else { return }
        audio.removeCachedCopy(DownloadedSong.key(videoId: videoId, itag: stream.itag))
    }

    /// The song's best copy, decoded off the main actor
    @concurrent private func cachedStream(_ videoId: String) async -> ResolvedStream? {
        await audio.cachedRecords(prefix: "\(videoId)-")
            .compactMap { try? JSONDecoder().decode(ResolvedStream.self, from: $0) }
            .max { $0.bitrate < $1.bitrate }
    }
}
