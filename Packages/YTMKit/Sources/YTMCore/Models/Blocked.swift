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
        for scalar in name.unicodeScalars {
            if scalar.isASCII {
                let value = scalar.value
                hasher.combine((65...90).contains(value) ? value + 32 : value)
            } else {
                // As UInt32 too, so the Kelvin sign keys as k
                for lower in scalar.properties.lowercaseMapping.unicodeScalars { hasher.combine(lower.value) }
            }
        }
        return hasher.finalize()
    }
}

/// Keeps songs out of queues, radios and shuffles, a list's artists by name alone
public struct Blocked: Sendable {
    public let artists: [ArtistRef]
    public let listed: ListedArtists?
    let explicit: Bool
    /// Video IDs
    let songs: Set<String>
    /// This session's ratings, which beat a row's own, while disliked songs are skipped; nil when they aren't
    let disliked: [String: Rating]?
    /// Exempt from `listed` and `tagged` alone, so one blocked by hand stays blocked
    let spared: [ArtistRef]
    /// Video IDs YouTube labels AI
    let tagged: Set<String>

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
    }

    public var isEmpty: Bool {
        artists.isEmpty && listed == nil && !explicit && songs.isEmpty && disliked == nil && tagged.isEmpty
    }

    /// Cheap when nothing is blocked
    public func has(_ track: Track) -> Bool {
        if explicit && track.isExplicit { return true }
        if songs.contains(track.id) { return true }
        if let disliked, (disliked[track.id] ?? track.rating) == .dislike { return true }
        if track.isBy(anyOf: artists) { return true }
        if tagged.contains(track.id), !track.isBy(anyOf: spared) { return true }
        guard let listed else { return false }
        return track.artists.contains { artist in listed.has(artist.name) && !isSpared(artist) }
    }

    private func isSpared(_ artist: ArtistRef) -> Bool {
        spared.contains(where: artist.matches)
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
