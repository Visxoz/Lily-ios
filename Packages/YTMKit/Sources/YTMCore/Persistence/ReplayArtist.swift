import Foundation

/// One artist over every month kept
public struct ReplayArtist: Sendable {
    public let minutes: Int
    public let plays: Int
    /// From one, among the artists Replay's top list can show
    public let rank: Int
    /// Most played first
    public let songs: [Track]
}

extension ReplayStats {
    /// Found by ID, else by name as Replay groups artists, nil when never played
    public func artist(id: String, name: String, top count: Int) -> ReplayArtist? {
        let heard = songs(of: .allTime).songs
        let ranked = artists(heard)
        let key = ranked.first { $0.value.item.id == id }?.key ?? name.lowercased()
        guard let mine = ranked[key], mine.tally.plays > 0 else { return nil }
        // Ahead as the top list orders them, those with no ID left out as it does
        let ahead = ranked.count(where: { other in
            other.key != key && other.value.item.id != nil
                && (other.value.tally != mine.tally ? other.value.tally > mine.tally : other.value.item.name < mine.item.name)
        })
        let theirs = heard.compactMap { song, tally -> Ranked<(id: String, song: Song)>? in
            guard let record = tracks[song], record.artists?.contains(where: { $0.name.lowercased() == key }) == true else { return nil }
            return Ranked(item: (id: song, song: record), tally: tally)
        }
        return ReplayArtist(
            minutes: Self.minutes(mine.tally.seconds),
            plays: mine.tally.plays,
            rank: ahead + 1,
            songs: Self.top(theirs, count) { $0.song.title }.map { $0.item.song.track(id: $0.item.id) }
        )
    }
}
