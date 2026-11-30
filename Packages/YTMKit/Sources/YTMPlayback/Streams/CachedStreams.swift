import Foundation
import YTMAudio
import YTMCore

/// A song whole in the play cache keeps the stream it resolved as, so offline it plays from that copy whatever its
/// quality and a song without one fails at once, while online the copy stands in only when YouTube can't be reached
extension PlayerController {
    private nonisolated static let offlineError = YTMError(.network, String(localized: "You're offline."))

    /// Offline is read as the song resolves, unknown as at launch counting as online
    /// A song retried on the free stream skips its copy, as that may be what failed
    func cachedFallback(
        for videoId: String, _ resolve: @escaping @Sendable () async throws -> ResolvedStream
    ) -> @Sendable () async throws -> ResolvedStream {
        let usesCopy = playback.forceFree != videoId
        return { [weak self] in
            if await self?.downloads.online == false {
                guard usesCopy, let stream = await self?.cachedStream(videoId) else { throw Self.offlineError }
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

    /// No headers, and the URL cut to its host and file parameters, as the rest is the phone's address and a signature
    /// dead within hours, and should the file be gone the refused URL is refreshed as any other
    nonisolated static func record(of stream: ResolvedStream) -> Data? {
        guard var parts = URLComponents(url: stream.url, resolvingAgainstBaseURL: false) else { return nil }
        parts.queryItems = parts.queryItems?.filter { AudioItem.fileParameters.contains($0.name) }
        guard let url = parts.url else { return nil }
        var kept = stream
        kept.url = url
        kept.headers = [:]
        return try? JSONEncoder().encode(kept)
    }

    /// The best of the song's copies, keyed by its ID and an itag, decoded off the main actor
    @concurrent private func cachedStream(_ videoId: String) async -> ResolvedStream? {
        await audio.cachedRecords(prefix: "\(videoId)-")
            .compactMap { try? JSONDecoder().decode(ResolvedStream.self, from: $0) }
            .max { $0.bitrate < $1.bitrate }
    }
}
