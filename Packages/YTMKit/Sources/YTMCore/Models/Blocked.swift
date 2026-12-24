import Foundation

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
            hasher.combine(UInt32(byte.asciiLowercased))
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

/// `ArtistRef.matches` over a whole list at once, by ID or folded name
public struct ArtistIndex: Equatable, Sendable {
    /// Up to this many are scanned, quicker than folding each name asked about
    private static let short = 4

    private let list: [ArtistRef]
    private let ids: Set<String>
    private let names: [String: [ArtistRef]]

    public init(_ list: [ArtistRef] = []) {
        self.list = list
        let indexed = list.count > Self.short ? list : []
        ids = Set(indexed.lazy.compactMap(\.id))
        names = Dictionary(grouping: indexed) { Self.key($0.name) }
    }

    public func contains(_ artist: ArtistRef) -> Bool {
        if list.count <= Self.short { return list.contains(where: artist.matches) }
        if let id = artist.id, ids.contains(id) { return true }
        // Folding can group distinct names, so keep the same check as a short list
        return names[Self.key(artist.name)]?.contains(where: artist.matches) == true
    }

    private static func key(_ name: String) -> String {
        if name.utf8.allSatisfy({ $0 < 0x80 }) { return name.lowercased() }
        let folded = name.folding(options: .caseInsensitive, locale: nil)
        // Case folding can move a combining mark, leave accents to the final comparison
        return String(folded.decomposedStringWithCanonicalMapping.unicodeScalars.filter {
            $0.properties.canonicalCombiningClass == .notReordered
        })
    }
}

/// Keeps songs out of queues, radios and shuffles, a list's artists by name alone
public struct Blocked: Sendable {
    public let artists: [ArtistRef]
    public let listed: ListedArtists?
    let explicit: Bool
    /// Video IDs
    let songs: Set<String>
    /// This session's ratings, which beat a row's own, while disliked songs are skipped, nil when they aren't
    let disliked: [String: Rating]?
    /// Video IDs YouTube labels AI
    let tagged: Set<String>
    private let artistLookup: ArtistIndex
    /// Exempt from `listed` and `tagged` alone, so one blocked by hand stays blocked
    private let sparedLookup: ArtistIndex

    public init(
        artists: [ArtistRef] = [], listed: ListedArtists? = nil, explicit: Bool = false, songs: Set<String> = [],
        disliked: [String: Rating]? = nil, spared: [ArtistRef] = [], tagged: Set<String> = []
    ) {
        self.artists = artists
        self.listed = listed
        self.explicit = explicit
        self.songs = songs
        self.disliked = disliked
        self.tagged = tagged
        artistLookup = ArtistIndex(artists)
        sparedLookup = ArtistIndex(spared)
    }

    public var isEmpty: Bool {
        artists.isEmpty && listed == nil && !explicit && songs.isEmpty && disliked == nil && tagged.isEmpty
    }

    /// Cheap when nothing is blocked
    public func has(_ track: Track) -> Bool {
        if explicit && track.isExplicit { return true }
        if songs.contains(track.id) { return true }
        if let disliked, (disliked[track.id] ?? track.rating) == .dislike { return true }
        if track.artists.contains(where: artistLookup.contains) { return true }
        if tagged.contains(track.id), !track.artists.contains(where: sparedLookup.contains) { return true }
        guard let listed else { return false }
        return track.artists.contains { artist in listed.has(artist.name) && !sparedLookup.contains(artist) }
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
