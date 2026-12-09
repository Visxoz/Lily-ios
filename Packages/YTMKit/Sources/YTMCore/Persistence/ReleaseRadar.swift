import Foundation

/// Releases dated by a track's upload, as YouTube gives years alone, or when first seen, a radar saved before the
/// dates starting afresh as it won't decode
public struct ReleaseRadar: Codable, Equatable, Sendable {
    struct Release: Codable, Equatable, Sendable {
        var card: Card
        var released: Date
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

    public var cards: [Card] {
        releases.map(\.card)
    }

    public var page: Page? {
        Section.cards("", cards, layout: .grid).map {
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
        return Array((subscribed + ranked.map { played[$0] }).filter { listed.insert($0).inserted }.prefix(artistsKept))
    }

    /// Those unread for a day, never read then read longest ago first so the day's reads go round them all
    func due(_ artists: [String], at now: Date) -> [String] {
        let due = artists.enumerated().filter { checked[$0.element].map { !Self.isRecent($0, at: now) } ?? true }
        let order = due.sorted { (checked[$0.element] ?? .distantPast, $0.offset) < (checked[$1.element] ?? .distantPast, $1.offset) }
        return order.prefix(readsLeft(at: now)).map(\.element)
    }

    func readsLeft(at now: Date) -> Int {
        max(Self.artistsPerDay - checked.values.count(where: { Self.isRecent($0, at: now) }), 0)
    }

    /// Those new to the artist's page from within the window's years, worth dating
    func unseen(_ cards: [Card], of artist: String, at now: Date) -> [Card] {
        let seen = known[artist]
        // YouTube's years are Gregorian whatever the phone's calendar
        let from = Calendar(identifier: .gregorian).component(.year, from: now.addingTimeInterval(-Self.keptFor))
        var taken = Set(releases.map(\.card.id))
        return cards.filter { card in
            guard seen?.contains(card.id) != true, taken.insert(card.id).inserted else { return false }
            // One without a year may be upcoming
            return card.year.map { $0 >= from } ?? (seen != nil)
        }
    }

    /// Nil for a failed read, a first read keeps those released within the window, a later one all that are new
    /// to the page as an album's track may be an older single's upload
    mutating func note(_ cards: [Card]?, released: [String: Date], of artist: String, at now: Date) {
        checked[artist] = now
        // Some channels give empty pages, so the first read waits
        guard let cards, !cards.isEmpty else { return }
        let seen = known[artist]
        let fresh = unseen(cards, of: artist, at: now).compactMap { card -> Release? in
            // One uploaded ahead of its release counts from now
            if let date = released[card.id], !Self.isBeforeWindow(date, at: now) { return Release(card: card, released: min(date, now)) }
            return seen == nil ? nil : Release(card: card, released: now)
        }
        if !fresh.isEmpty { releases = (fresh + releases).sorted { $0.released > $1.released } }
        let ids = cards.map(\.id)
        known[artist] = Array((ids + (seen ?? []).filter { !ids.contains($0) }).prefix(Self.knownPerArtist))
    }

    /// Drops old releases and the artists read longest ago
    mutating func trim(at now: Date) {
        releases.removeAll { !Self.isKept($0.released, at: now) }
        let kept = Set(checked.sorted { $0.value > $1.value }.prefix(Self.artistsKept).map(\.key))
        checked = checked.filter { kept.contains($0.key) }
        known = known.filter { kept.contains($0.key) }
    }

    /// Within the window and not ahead of `now`
    private static func isKept(_ date: Date, at now: Date) -> Bool {
        (0...keptFor).contains(now.timeIntervalSince(date))
    }

    static func isBeforeWindow(_ date: Date, at now: Date) -> Bool {
        now.timeIntervalSince(date) > keptFor
    }

    /// Not a time ahead of `now`, as the clock may have been set back
    private static func isRecent(_ date: Date, at now: Date) -> Bool {
        (0..<day).contains(now.timeIntervalSince(date))
    }
}

extension Card {
    /// The year ending an album's subtitle
    var year: Int? {
        subtitle.components(separatedBy: " • ").last.flatMap { Formatting.year($0).flatMap(Int.init) }
    }
}
