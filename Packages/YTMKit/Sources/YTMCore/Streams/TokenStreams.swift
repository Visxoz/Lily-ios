import Foundation

/// The free path once YouTube refuses visionOS, ahead of lesser clients, using YouTube Music's own web client signed
/// out with a PO token, playing scrambled URLs with the token added or by SABR alone
struct TokenStreams: Sendable {
    let innerTube: InnerTube
    let store: FileStore

    /// Its streams' `client`, so googlevideo refusing one drops the tokens
    static let client = ClientProfile.webRemix.name

    /// `sabrOnly` takes SABR even where a URL is offered, as a SABR stream's fresh address must be
    func resolve(
        videoId: String, maxKbps: Int?, itag: Int?, visitorData: String, sabrOnly: Bool = false, awaitFresh: Bool = false
    ) async throws -> ResolvedStream {
        try await POTokens.shared.available(for: videoId)
        // Minted while the player answers
        async let token = POTokens.shared.token(for: videoId)
        let player = try await PlayerScripts.shared.player(store: store, awaitFresh: awaitFresh)
        let response = try PlayerResponse(json: await PremiumResolver(innerTube: innerTube, player: player).request(
            videoId: videoId, as: .webRemix, authenticated: false, visitorData: visitorData
        ))
        let config = response.sabrConfig.flatMap { Data(base64URLEncoded: $0) }
        let overSABR = response.sabrAddress != nil && config != nil
        let chosen = if let itag {
            sameFormat(response.formats, itag: itag) { overSABR || $0.url != nil || $0.signatureCipher != nil }
        } else {
            bestAudio(response.formats, maxKbps: maxKbps, overSABR: overSABR)
        }
        guard let format = chosen else { throw StreamResolver.noAudio }
        var stream: ResolvedStream
        if !sabrOnly, format.url != nil || format.signatureCipher != nil {
            let url = try await PremiumResolver.unscramble(format, with: player)
            stream = makeStream(format, url: try Self.adding(try await token, to: url), userAgent: Browser.safari, response: response, isPremium: false)
        } else {
            guard let address = response.sabrAddress, let config, let lastModified = format.lastModified,
                  let seconds = format.durationSeconds, let durationMs = Int64(exactly: (seconds * 1000).rounded()),
                  format.contentLength != nil
            else { throw StreamResolver.noAudio }
            let url = try await PremiumResolver.unscramble(address: address, signature: nil, with: player)
            // The stream's requests take it from the cache
            _ = try await token
            stream = makeStream(format, url: url, userAgent: Browser.safari, response: response, isPremium: false)
            stream.sabr = SABRDetails(
                videoId: videoId, lastModified: lastModified, xtags: format.xtags, config: config,
                durationMs: durationMs
            )
        }
        stream.client = Self.client
        return stream
    }

    private static let tokenAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))

    /// Appended as is, so the signed parameters before it keep their exact escaping
    static func adding(_ token: String, to url: URL) throws -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let value = token.addingPercentEncoding(withAllowedCharacters: tokenAllowed)
        else { throw StreamResolver.noAudio }
        parts.percentEncodedQueryItems = (parts.percentEncodedQueryItems ?? []) + [URLQueryItem(name: "pot", value: value)]
        guard let url = parts.url, HTTP.isStream(url) else { throw StreamResolver.noAudio }
        return url
    }
}
