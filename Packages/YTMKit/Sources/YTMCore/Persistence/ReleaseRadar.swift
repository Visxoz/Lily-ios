import Foundation

/// Releases dated when first seen, as YouTube gives years alone
public struct ReleaseRadar: Codable, Equatable, Sendable {
    struct Release: Codable, Equatable, Sendable {
        var card: Card
        var seen: Date
    }

    static let artistsPerDay = 30
    static let readsAtOnce = 3
    static let day: TimeInterval = 24 * 60 * 60
    static let keptFor = 60 * day
    private static let knownPerArtist = 50
    static let artistsKept = 100

    /// Newest first
    var releases: [Release] = []
    /// When each artist's page was last read, or failed
    var checked: [String: Date] = [:]
    /// Release IDs seen, newest first
    var known: [String: [String]] = [:]

    public var page: Page? {
        Section.cards("", releases.map(\.card), layout: .grid).map {
            Page(header: PageHeader(label: String(localized: "New releases"), title: String(localized: "Release Radar")), sections: [$0])
        }
    }

    /// Subscriptions, then most songs heard, as history holds each song once
    static func artists(library: Page?, heard: [Track]) -> [String] {
        var subscribed: [String] = []
        for case .cards(let section) in library?.sections ?? [] {
            subscribed += section.cards.filter { $0.kind == .artist }.map(\.id)
        }
        var plays: [String: Int] = [:]
        var played: [String] = []
        // A video's artist may be its uploader's channel, and an episode's is its show
        for track in heard where !track.isVideo && !track.isEpisode {
            guard let id = track.firstArtistId else { continue }
            if plays[id] == nil { played.append(id) }
            plays[id, default: 0] += 1
        }
        // Ties keep the latest played first
        let ranked = played.indices.sorted { a, b in
            let (x, y) = (plays[played[a], default: 0], plays[played[b], default: 0])
            return x != y ? x > y : a < b
        }
        var listed = Set<String>()
        return Array((subscribed + ranked.map { played[$0] }).filter { listed.insert($0).inserted }.prefix(artistsPerDay))
    }

    /// Those unread for a day, within the day's reads left
    func due(_ artists: [String], at now: Date) -> [String] {
        let due = artists.filter { checked[$0].map { !Self.isRecent($0, at: now) } ?? true }
        return Array(due.prefix(readsLeft(at: now)))
    }

    func readsLeft(at now: Date) -> Int {
        max(Self.artistsPerDay - checked.values.count(where: { Self.isRecent($0, at: now) }), 0)
    }

    /// Nil for a failed read, a first read keeps this year's, later ones from last year
    mutating func note(_ cards: [Card]?, of artist: String, at now: Date) {
        checked[artist] = now
        // YouTube's years are Gregorian whatever the phone's calendar
        let date = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: now)
        // Some channels give empty pages, so the first read waits
        guard let cards, !cards.isEmpty, let thisYear = date.year else { return }
        // In January a first read keeps last year's too
        let firstFrom = date.month == 1 ? thisYear - 1 : thisYear
        let seen = known[artist]
        var taken = Set(releases.map(\.card.id))
        let fresh = cards.filter { card in
            guard seen?.contains(card.id) != true, taken.insert(card.id).inserted else { return false }
            // One without a year may be upcoming
            guard let year = card.year else { return seen != nil }
            return year >= (seen == nil ? firstFrom : thisYear - 1)
        }
        releases.insert(contentsOf: fresh.map { Release(card: $0, seen: now) }, at: 0)
        let ids = cards.map(\.id)
        known[artist] = Array((ids + (seen ?? []).filter { !ids.contains($0) }).prefix(Self.knownPerArtist))
    }

    /// Drops old releases and the artists read longest ago
    mutating func trim(at now: Date) {
        releases.removeAll { !(0...Self.keptFor).contains(now.timeIntervalSince($0.seen)) }
        let kept = Set(checked.sorted { $0.value > $1.value }.prefix(Self.artistsKept).map(\.key))
        checked = checked.filter { kept.contains($0.key) }
        known = known.filter { kept.contains($0.key) }
    }

    /// Not a time ahead of `now`, as the clock may have been set back
    private static func isRecent(_ date: Date, at now: Date) -> Bool {
        (0..<day).contains(now.timeIntervalSince(date))
    }
}

extension Card {
    /// The year ending an album's subtitle
    var year: Int? {
        subtitle.components(separatedBy: " • ").last.flatMap { Formatting.isYear($0) ? Int($0) : nil }
    }
}
