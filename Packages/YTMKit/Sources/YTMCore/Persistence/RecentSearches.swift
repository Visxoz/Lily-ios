import Foundation

/// The last few searches, newest first.
public struct RecentSearches: Codable, Sendable {
    static let limit = 5
    static let playedLimit = 8

    public private(set) var queries: [String]
    /// Songs started from search results, newest first, once each
    public private(set) var played: [Track] = []

    /// Replays `queries` oldest first through `record`, so blanks, repeats and more than the limit never get in.
    public init(queries: [String] = []) {
        self.queries = []
        for query in queries.reversed() { record(query) }
    }

    public init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        self.init(queries: try file.decode([String].self, forKey: .queries))
        // Absent from files saved before songs were kept
        for track in (try file.decodeIfPresent([Track].self, forKey: .played) ?? []).reversed() { recordPlay(track) }
    }

    /// Puts `track` first, dropping an earlier play of it, false when nothing changed. Episodes are left to their shows.
    @discardableResult
    public mutating func recordPlay(_ track: Track) -> Bool {
        let track = track.unrated
        guard !track.isEpisode, played.first != track else { return false }
        played.removeAll { $0.id == track.id }
        played.insert(track, at: 0)
        if played.count > Self.playedLimit { played.removeLast(played.count - Self.playedLimit) }
        return true
    }

    /// Puts `query` first, dropping an earlier search for it whatever its capitals.
    public mutating func record(_ query: String) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, queries.first != query, !JamInvite.isPrivateText(query) else { return }
        remove(query)
        queries.insert(query, at: 0)
        if queries.count > Self.limit { queries.removeLast(queries.count - Self.limit) }
    }

    /// Drops `query`, whatever its capitals.
    public mutating func remove(_ query: String) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        queries.removeAll { $0.caseInsensitiveCompare(query) == .orderedSame }
    }
}
