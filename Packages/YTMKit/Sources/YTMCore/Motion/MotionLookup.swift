import Foundation
import os

/// What every catalogue's lookup shares: names as a match compares them, and requests kept to the setting's networks.
enum MotionLookup {
    private static let alphanumerics = CharacterSet.alphanumerics

    /// The whole credit and each name it joins, never part of one, as "Low" in "Flowers".
    static func credits(_ name: String) -> [String] {
        let whole = normalised(name)
        guard name.utf8.contains(where: { $0 == UInt8(ascii: ",") || $0 == UInt8(ascii: "&") }) else { return [whole] }
        return [whole] + name.split { $0 == "," || $0 == "&" }.map { normalised(String($0)) }
    }

    static func normalised(_ name: String) -> String {
        let trimmed = stripEditionSuffix(name[...])
        if trimmed.utf8.allSatisfy({ $0 < 0x80 }) {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(trimmed.utf8.count)
            for byte in trimmed.utf8 {
                if byte >= 48 && byte <= 57 || byte >= 97 && byte <= 122 {
                    bytes.append(byte)
                } else if byte >= 65 && byte <= 90 {
                    bytes.append(byte | 0x20)
                }
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        return String(folded(trimmed).unicodeScalars.filter(alphanumerics.contains))
    }

    /// An album's name as a match compares it, one of only symbols as itself, so ÷ matches only ÷
    static func album(_ name: String) -> String {
        let normalised = normalised(name)
        return normalised.isEmpty ? folded(stripEditionSuffix(name[...])).trimmingCharacters(in: .whitespaces) : normalised
    }

    private static func stripEditionSuffix(_ name: Substring) -> Substring {
        var name = name
        for suffix in [" - Single", " - EP"] where name.hasSuffix(suffix) {
            name = name.dropLast(suffix.count)
        }
        return name
    }

    private static func folded(_ name: Substring) -> String {
        name.folding(options: .diacriticInsensitive, locale: nil).lowercased()
    }

    /// The items surely the song, by title, a credit and the length where known, those on its album first
    static func sure<Item>(
        _ items: [Item], title: String, artist: String, album: String?, duration: Int?,
        _ read: (Item) -> (name: String?, artists: [String], album: String?, seconds: Double?)
    ) -> [Item] {
        let title = normalised(title)
        let artist = normalised(artist)
        // A name of only symbols would match every other such name.
        guard !title.isEmpty, !artist.isEmpty else { return [] }
        let album = album.map(Self.album).flatMap { $0.isEmpty ? nil : $0 }
        var onAlbum: [Item] = [], elsewhere: [Item] = []
        for item in items {
            let song = read(item)
            guard song.name.map(normalised) == title, song.artists.contains(where: { credits($0).contains(artist) }),
                  duration.map({ duration in song.seconds.map { abs($0 - Double(duration)) <= 3 } ?? false }) ?? true
            else { continue }
            if song.album.map(Self.album) == album { onAlbum.append(item) } else { elsewhere.append(item) }
        }
        return onAlbum + elsewhere
    }

    static func url(_ host: String, _ path: String, _ query: [URLQueryItem]) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        components.queryItems = query
        // Left as it is, a "+" in a name would be read as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    /// `constrained` lets Low Data Mode carry what the user asked for, never art fetched by itself
    static func request(_ url: URL, cellular: Bool, constrained: Bool = false) -> URLRequest {
        var request = URLRequest(url: url)
        request.allowsExpensiveNetworkAccess = cellular
        request.allowsConstrainedNetworkAccess = constrained
        return request
    }

    /// Uses `HTTP.api` by default so small metadata and stills reuse warm pools, pass `HTTP.clips` for multi-MB scripts
    /// and clip-host playlists
    static func fetch(
        _ url: URL, cellular: Bool, constrained: Bool = false, session: URLSession = HTTP.api
    ) async throws -> Data {
        try await ThirdParty.shared.data(for: request(url, cellular: cellular, constrained: constrained), session: session)
    }

    /// Streams response chunks through `ThirdParty` so callers can stop once they find what they need
    static func chunks(
        _ url: URL, cellular: Bool, constrained: Bool = false, session: URLSession = HTTP.api
    ) async throws -> AsyncThrowingStream<Data, any Error> {
        try await ThirdParty.shared.chunks(for: request(url, cellular: cellular, constrained: constrained), session: session)
    }

    /// Scans a chunk stream with a trailing overlap, stopping as soon as `find` matches or past `limit` bytes
    static func scan<Chunks: AsyncSequence, Match>(
        _ chunks: Chunks,
        overlap: Int,
        limit: Int,
        find: (_ window: [UInt8], _ isFinal: Bool) -> Match?
    ) async throws -> Match? where Chunks.Element == Data {
        let tail = max(0, overlap)
        var window: [UInt8] = []
        window.reserveCapacity(max(0, min(limit, tail + (16 << 10))))
        var total = 0
        do {
            for try await chunk in chunks {
                guard !chunk.isEmpty else { continue }
                try Task.checkCancellation()
                let remaining = limit - total
                guard remaining > 0 else { return nil }
                let hitLimit = chunk.count >= remaining
                if hitLimit {
                    window.append(contentsOf: chunk.prefix(remaining))
                    total = limit
                } else {
                    window.append(contentsOf: chunk)
                    total += chunk.count
                }
                if let match = find(window, false) { return match }
                if hitLimit { return nil }
                if window.count > tail {
                    window.removeFirst(window.count - tail)
                }
            }
        } catch let error as URLError {
            throw HTTP.surfaced(error)
        }
        return find(window, true)
    }

    /// True for mid-request or non-429 server errors, false for local offline refusals and rate limits
    static func shouldBackOffNetwork(after error: any Error) -> Bool {
        if let urlError = error as? URLError {
            return urlError.code != .cancelled
                && urlError.networkUnavailableReason == nil
                && ![.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff].contains(urlError.code)
        }
        guard let error = error as? YTMError else { return false }
        switch error.kind {
        case .network:
            return error != .offline && !error.constrained
        case .http:
            return error.status != 429
        default:
            return false
        }
    }

    /// Loads a value from durable storage, migrating a valid legacy copy from Caches once if found
    static func loadMigrating<Value>(
        from file: URL, legacyFile: URL?, parse: (Data) -> Value?
    ) -> Value? {
        if let data = try? Data(contentsOf: file), let value = parse(data) {
            return value
        }
        guard let legacyFile, legacyFile != file, let data = try? Data(contentsOf: legacyFile) else { return nil }
        guard let value = parse(data) else {
            try? FileManager.default.removeItem(at: legacyFile)
            return nil
        }
        if file.save(data, log: .motion) {
            file.excludeFromBackups()
            try? FileManager.default.removeItem(at: legacyFile)
        }
        return value
    }
}
