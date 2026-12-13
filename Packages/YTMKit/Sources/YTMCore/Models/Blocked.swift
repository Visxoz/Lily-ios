/// Sorted hashes of lower-cased names, far smaller than strings, clashes accepted
public struct ListedArtists: Sendable {
    private let keys: [Int]

    public init(_ names: some Sequence<Substring>) {
        keys = Set(names.lazy.map(Self.key)).sorted()
    }

    public var count: Int { keys.count }

    public func has(_ name: String) -> Bool {
        let key = Self.key(Substring(name))
        var (low, high) = (0, keys.count)
        while low < high {
            let middle = (low + high) / 2
            if keys[middle] < key { low = middle + 1 } else { high = middle }
        }
        return low < keys.count && keys[low] == key
    }

    /// Folds while hashing so ASCII allocates nothing, unsaved as `Hasher` is seeded per launch
    private static func key(_ name: Substring) -> Int {
        var hasher = Hasher()
        let utf8 = name.utf8
        var allASCII = true
        for byte in utf8 {
            if byte >= 0x80 {
                allASCII = false
                break
            }
            hasher.combine(UInt32(byte >= 65 && byte <= 90 ? byte | 0x20 : byte))
        }
        if allASCII { return hasher.finalize() }
        var unicodeHasher = Hasher()
        for scalar in name.unicodeScalars {
            if scalar.isASCII {
                let value = scalar.value
                unicodeHasher.combine((65...90).contains(value) ? value + 32 : value)
            } else {
                // As UInt32 too, so the Kelvin sign keys as k
                for lower in scalar.properties.lowercaseMapping.unicodeScalars { unicodeHasher.combine(lower.value) }
            }
        }
        return unicodeHasher.finalize()
    }
}

/// Keeps songs out of queues, radios and shuffles, a list's artists by name alone
public struct Blocked: Sendable {
    private struct ArtistLookup: Sendable {
        let ids: Set<String>
        let asciiNames: Set<String>
        let nonASCII: [ArtistRef]
        let all: [ArtistRef]

        init(_ list: [ArtistRef]) {
            var ids: Set<String> = []
            ids.reserveCapacity(list.count)
            var asciiNames: Set<String> = []
            asciiNames.reserveCapacity(list.count)
            var nonASCII: [ArtistRef] = []
            for artist in list {
                if let id = artist.id { ids.insert(id) }
                if let ascii = Self.asciiLower(artist.name) {
                    asciiNames.insert(ascii)
                } else {
                    nonASCII.append(artist)
                }
            }
            self.ids = ids
            self.asciiNames = asciiNames
            self.nonASCII = nonASCII
            all = list
        }

        func contains(_ artist: ArtistRef) -> Bool {
            if let id = artist.id, ids.contains(id) { return true }
            if let ascii = Self.asciiLower(artist.name) {
                return asciiNames.contains(ascii) || (!nonASCII.isEmpty && nonASCII.contains(where: artist.matches))
            }
            // Non-ASCII queries check the full list so Kelvin/long-s match ASCII entries too
            return all.contains(where: artist.matches)
        }

        private static func asciiLower(_ name: String) -> String? {
            let utf8 = name.utf8
            var hasUpper = false
            for byte in utf8 {
                if byte >= 0x80 { return nil }
                if byte >= 65, byte <= 90 { hasUpper = true }
            }
            if !hasUpper { return name }
            return String(unsafeUninitializedCapacity: utf8.count) { buf in
                var i = 0
                for byte in utf8 {
                    buf[i] = byte >= 65 && byte <= 90 ? byte | 0x20 : byte
                    i += 1
                }
                return i
            }
        }
    }

    public let artists: [ArtistRef]
    public let listed: ListedArtists?
    let explicit: Bool
    /// Video IDs
    let songs: Set<String>
    /// This session's ratings, which beat a row's own, while disliked songs are skipped, nil when they aren't
    let disliked: [String: Rating]?
    /// Exempt from `listed` and `tagged` alone, so one blocked by hand stays blocked
    let spared: [ArtistRef]
    /// Video IDs YouTube labels AI
    let tagged: Set<String>
    /// Built only past a handful of entries so small configs pay zero setup cost
    private let artistLookup: ArtistLookup?
    private let sparedLookup: ArtistLookup?

    public init(
        artists: [ArtistRef] = [], listed: ListedArtists? = nil, explicit: Bool = false, songs: Set<String> = [],
        disliked: [String: Rating]? = nil, spared: [ArtistRef] = [], tagged: Set<String> = []
    ) {
        self.artists = artists
        self.listed = listed
        self.explicit = explicit
        self.songs = songs
        self.disliked = disliked
        self.spared = spared
        self.tagged = tagged
        artistLookup = artists.count > 4 ? ArtistLookup(artists) : nil
        sparedLookup = spared.count > 4 ? ArtistLookup(spared) : nil
    }

    public var isEmpty: Bool {
        artists.isEmpty && listed == nil && !explicit && songs.isEmpty && disliked == nil && tagged.isEmpty
    }

    /// Cheap when nothing is blocked
    public func has(_ track: Track) -> Bool {
        if explicit && track.isExplicit { return true }
        if songs.contains(track.id) { return true }
        if let disliked, (disliked[track.id] ?? track.rating) == .dislike { return true }
        if isBlockedArtist(track) { return true }
        if tagged.contains(track.id), !isSparedTrack(track) { return true }
        guard let listed else { return false }
        return track.artists.contains { artist in listed.has(artist.name) && !isSpared(artist) }
    }

    private func isBlockedArtist(_ track: Track) -> Bool {
        if let artistLookup { return track.artists.contains { artistLookup.contains($0) } }
        return track.isBy(anyOf: artists)
    }

    private func isSparedTrack(_ track: Track) -> Bool {
        if let sparedLookup { return track.artists.contains { sparedLookup.contains($0) } }
        return track.isBy(anyOf: spared)
    }

    private func isSpared(_ artist: ArtistRef) -> Bool {
        if let sparedLookup { return sparedLookup.contains(artist) }
        return spared.contains(where: artist.matches)
    }
}

extension Page {
    /// Hide takes explicit songs off pages, the same page uncopied with none, the header list kept so Play stays its own
    public func leavingOutExplicit() -> Page {
        guard sections.contains(where: \.hasExplicit) else { return self }
        var page = self
        page.sections = sections.enumerated().compactMap { at, section in
            guard section.hasExplicit else { return section }
            switch section {
            case .tracks(var list):
                list.tracks.removeAll(where: \.isExplicit)
                return list.tracks.isEmpty && list.more == nil && (at > 0 || header == nil) ? nil : .tracks(list)
            case .cards(var list):
                list.cards.removeAll { $0.track?.isExplicit == true }
                return list.cards.isEmpty && list.more == nil ? nil : .cards(list)
            }
        }
        return page
    }
}

extension Section {
    fileprivate var hasExplicit: Bool {
        switch self {
        case .tracks(let list): list.tracks.contains(where: \.isExplicit)
        case .cards(let list): list.cards.contains { $0.track?.isExplicit == true }
        }
    }
}
