import Foundation

extension YTMusic {
    /// The free path: visionOS, the web client with a PO token, then AAC-only clients, best_audio within the quality's cap
    /// (Opus first, AAC after). With `itag`, that format only, so a download can carry on from another client's URL.
    @concurrent
    public func stream(videoId: String, quality: AudioQuality, itag: Int? = nil) async throws -> ResolvedStream {
        try await StreamResolver(innerTube: innerTube, store: store).resolve(videoId: videoId, maxKbps: quality.maxKbps, itag: itag)
    }

    /// Fetches a SABR stream's byte ranges, nil for a stream with a plain URL. A lapsed address is asked for afresh.
    public func sabrFetch(for stream: ResolvedStream) -> (@Sendable (Range<Int64>) -> AsyncThrowingStream<Data, any Error>)? {
        guard let details = stream.sabr else { return nil }
        let (innerTube, store, itag) = (innerTube, store, stream.itag)
        let session = SABRStream(stream: stream, details: details, reload: {
            let visitor = try await innerTube.visitorData()
            let fresh = try await TokenStreams(innerTube: innerTube, store: store)
                .resolve(videoId: details.videoId, maxKbps: nil, itag: itag, visitorData: visitor, sabrOnly: true)
            guard let sabr = fresh.sabr, sabr.lastModified == details.lastModified, fresh.contentLength == stream.contentLength
            else { throw StreamResolver.noAudio }
            return (fresh.url, sabr)
        })
        return session.bytes
    }

    /// Asks `client`'s streams last for the rest of the session, as googlevideo cuts them off here; the token path's
    /// drops its tokens. A cut readies the player script, and the tokens once no client is left ahead of them.
    public func cutOffStreams(of client: String) async {
        guard client != TokenStreams.client else { return await POTokens.shared.discard() }
        let allCut = StreamResolver.cutOff(client: client)
        Task { [store] in
            _ = try? await PlayerScripts.shared.player(store: store)
            if allCut { await POTokens.shared.prepare() }
        }
    }
}
