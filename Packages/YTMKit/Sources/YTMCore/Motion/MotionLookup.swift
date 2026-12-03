import Foundation

/// What every catalogue's lookup shares: names as a match compares them, and requests kept to the setting's networks.
enum MotionLookup {
    /// The whole credit and each name it joins, never part of one, as "Low" in "Flowers".
    static func credits(_ name: String) -> [String] {
        [normalised(name)] + name.split { $0 == "," || $0 == "&" }.map { normalised(String($0)) }
    }

    static func normalised(_ name: String) -> String {
        String(folded(name).unicodeScalars.filter(CharacterSet.alphanumerics.contains))
    }

    /// An album's name as a match compares it, one of only symbols as itself, so ÷ matches only ÷
    static func album(_ name: String) -> String {
        let normalised = normalised(name)
        return normalised.isEmpty ? folded(name).trimmingCharacters(in: .whitespaces) : normalised
    }

    private static func folded(_ name: String) -> String {
        var name = name[...]
        for suffix in [" - Single", " - EP"] where name.hasSuffix(suffix) {
            name = name.dropLast(suffix.count)
        }
        return name.folding(options: .diacriticInsensitive, locale: nil).lowercased()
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

    /// On `HTTP.clips`, so a script of several MB ends only on silence, and playlists share their clip's connection.
    static func fetch(_ url: URL, cellular: Bool, constrained: Bool = false) async throws -> Data {
        try await ThirdParty.shared.data(for: request(url, cellular: cellular, constrained: constrained), session: HTTP.clips)
    }
}
