import Foundation

/// A song named by its sound
public struct RecognisedSong: Equatable, Sendable {
    public let title: String
    public let artist: String
    /// Empty if none
    public let album: String
    public let artwork: String?

    /// To search YouTube Music by
    public var query: String { "\(title) \(artist)" }
}

/// Shazam's own lookup, as ShazamKit needs a service a free Apple account can't turn on. Only a signature is sent, from
/// which the sound can't be had back, under IDs made afresh each time
public enum Shazam {
    static let host = "amp.shazam.com"

    /// Nil when Shazam doesn't know it
    @concurrent
    public static func song(signature: Data, milliseconds: Int) async throws -> RecognisedSong? {
        try song(in: await ThirdParty.shared.data(for: request(signature: signature, milliseconds: milliseconds)))
    }

    static func request(signature: Data, milliseconds: Int) throws -> URLRequest {
        let path = "/discovery/v5/en/US/android/-/tag/\(UUID().uuidString)/\(UUID().uuidString)"
        let options: KeyValuePairs<String, String?> = [
            "sync": "true", "webv3": "true", "sampling": "true", "connected": "", "shazamapiversion": "v3", "sharehub": "true", "video": "v3",
        ]
        guard let url = LyricsSite.url(host, path, options) else { throw YTMError.unsendable }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("en_US", forHTTPHeaderField: "Content-Language")
        request.setValue("Lily", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "signature": ["uri": "data:audio/vnd.shazam.sig;base64,\(signature.base64EncodedString())", "samplems": milliseconds],
            "timestamp": Int(Date.now.timeIntervalSince1970 * 1_000), "timezone": "UTC",
            "context": [String: Any](), "geolocation": [String: Any](),
        ] as [String: Any])
        return request
    }

    static func song(in data: Data) throws -> RecognisedSong? {
        let track = try LyricsSite.json(data)["track"]
        guard let title = track["title"].string, let artist = track["subtitle"].string, !title.isEmpty, !artist.isEmpty else { return nil }
        let album = track["sections"].array.lazy.flatMap { $0["metadata"].array }.first { $0["title"].string == "Album" }
        return RecognisedSong(
            title: title, artist: artist, album: album?["text"].string ?? "",
            artwork: track["images", "coverarthq"].string ?? track["images", "coverart"].string
        )
    }
}

extension YTMusic {
    /// `song` on YouTube Music, nil without a sure match or when it can't be asked
    @concurrent
    public func track(for song: RecognisedSong) async -> Track? {
        guard case .tracks(let found)? = try? await search(song.query, .songs) else { return nil }
        return song.row.song(among: found.tracks)
    }
}

extension RecognisedSong {
    var row: ImportRow { ImportRow(title: title, artist: artist, album: album) }
}
