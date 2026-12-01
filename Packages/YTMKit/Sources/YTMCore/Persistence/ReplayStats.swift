import Foundation

/// By the phone's calendar as the play began
public struct ReplayMonth: Codable, Hashable, Comparable, Sendable {
    public let year: Int
    public let month: Int

    public static func < (a: Self, b: Self) -> Bool {
        (a.year, a.month) < (b.year, b.month)
    }
}

// Apart, so the memberwise init stays
extension ReplayMonth {
    public init(_ date: Date, calendar: Calendar) {
        let parts = calendar.dateComponents([.year, .month], from: date)
        self.init(year: parts.year ?? 0, month: parts.month ?? 1)
    }
}

public enum ReplayPeriod: Hashable, Sendable {
    case month(ReplayMonth)
    case year(Int)
    case allTime

    func contains(_ month: ReplayMonth) -> Bool {
        switch self {
        case .month(let only): month == only
        case .year(let year): month.year == year
        case .allTime: true
        }
    }
}

/// Most played first, ties going to the longer heard
public struct ReplaySummary: Sendable {
    public let minutes: Int
    public let plays: Int
    public let songs: [Track]
    /// Plays of the first in `songs`
    public let topSongPlays: Int
    /// Without art, as none is kept for artists
    public let artists: [Card]
    public let albums: [Card]
}

/// On-device listening per month, artists and albums worked out from songs
public struct ReplayStats: Codable, Sendable {
    static let monthLimit = 36
    static let songLimit = 300

    struct Tally: Codable, Hashable, Comparable, Sendable {
        var plays = 0
        var seconds = 0

        static func < (a: Self, b: Self) -> Bool {
            (a.plays, a.seconds) < (b.plays, b.seconds)
        }

        static func += (a: inout Self, b: Self) {
            a.plays += b.plays
            a.seconds += b.seconds
        }
    }

    struct Month: Codable, Sendable {
        let key: ReplayMonth
        var songs: [String: Tally]
        /// Songs since dropped included
        var total = Tally()
    }

    /// Only what rows and the artist and album lists need
    struct Song: Codable, Sendable {
        var title: String
        var artists: [ArtistRef]?
        var album: AlbumRef?
        var duration: Int?
        var thumbnail: String?
        /// Keeps an album's songs gapless in order
        var trackNumber: Int?
        // Nil over false so most save neither, named as in `Track` so its records read
        var isVideo: Bool?
        var upload: Bool?

        init(_ track: Track) {
            title = track.title
            artists = track.artists.isEmpty ? nil : track.artists
            album = track.album
            duration = track.duration
            thumbnail = track.thumbnail
            trackNumber = track.trackNumber
            isVideo = track.isVideo ? true : nil
            upload = track.isUpload ? true : nil
        }

        func track(id: String) -> Track {
            Track(
                id: id, title: title, artists: artists ?? [], album: album, duration: duration, thumbnail: thumbnail,
                trackNumber: trackNumber, isVideo: isVideo == true, isUpload: upload == true
            )
        }
    }

    private struct Ranked<Item> {
        var item: Item
        var tally = Tally()
    }

    /// Newest first
    private(set) var months: [Month] = []
    private(set) var tracks: [String: Song] = [:]

    public init() {}

    public var isEmpty: Bool { months.isEmpty }

    /// Zero `plays` adds time to one counted, false when nothing changed
    @discardableResult
    public mutating func add(_ track: Track, plays: Int, seconds: Double, at date: Date, calendar: Calendar) -> Bool {
        add(track.id, Song(track), Tally(plays: plays, seconds: Int(seconds.rounded())), in: ReplayMonth(date, calendar: calendar))
    }

    /// Plays recorded before the saved file was read
    public mutating func merge(_ newer: ReplayStats) {
        for month in newer.months {
            for (id, tally) in month.songs {
                if let song = newer.tracks[id] { add(id, song, tally, in: month.key) }
            }
        }
    }

    /// Then earlier months and years with plays, newest first
    public func periods(now: Date, calendar: Calendar) -> [ReplayPeriod] {
        let current = ReplayMonth(now, calendar: calendar)
        let earlier = months.map(\.key).filter { $0 != current }
        let years = Set(earlier.map(\.year)).subtracting([current.year]).sorted(by: >)
        return [.month(current), .year(current.year), .allTime] + earlier.map(ReplayPeriod.month) + years.map(ReplayPeriod.year)
    }

    /// Each list holds `count` at most
    public func summary(of period: ReplayPeriod, top count: Int) -> ReplaySummary {
        var songs: [String: Tally] = [:]
        var total = Tally()
        for month in months where period.contains(month.key) {
            total += month.total
            for (id, tally) in month.songs { songs[id, default: Tally()] += tally }
        }
        var heard: [Ranked<(id: String, song: Song)>] = []
        // By name, as some rows lack an ID, taking any song's ID
        var artists: [String: Ranked<ArtistRef>] = [:]
        var albums: [String: Ranked<Song>] = [:]
        for (id, tally) in songs {
            guard let song = tracks[id] else { continue }
            heard.append(Ranked(item: (id: id, song: song), tally: tally))
            for artist in song.artists ?? [] {
                let key = artist.name.lowercased()
                artists[key, default: Ranked(item: artist)].tally += tally
                if artists[key]?.item.id == nil { artists[key]?.item = artist }
            }
            if let album = song.album { albums[album.id, default: Ranked(item: song)].tally += tally }
        }
        let top = Self.top(heard, count) { $0.song.title }
        return ReplaySummary(
            minutes: Self.minutes(total.seconds),
            plays: total.plays,
            songs: top.map { $0.item.song.track(id: $0.item.id) },
            topSongPlays: top.first?.tally.plays ?? 0,
            artists: Self.top(artists.values.filter { $0.item.id != nil }, count, name: \.name).compactMap { ranked in
                ranked.item.id.map { Card(kind: .artist, id: $0, title: ranked.item.name, subtitle: Formatting.plays(ranked.tally.plays)) }
            },
            albums: Self.top(albums.values, count) { $0.album?.name ?? "" }.compactMap { ranked in
                ranked.item.album.map { album in
                    Card(
                        kind: .album, id: album.id, title: album.name, subtitle: Formatting.plays(ranked.tally.plays),
                        thumbnail: ranked.item.thumbnail.map { Thumbnail.resized($0, edge: Thumbnail.card) }
                    )
                }
            }
        )
    }

    /// Twelve, January first, with the time of songs since dropped
    public func minutesByMonth(of year: Int) -> [Int] {
        var seconds = Array(repeating: 0, count: 12)
        // A calendar or a file can hold a thirteenth
        for month in months where month.key.year == year && (1...12).contains(month.key.month) {
            seconds[month.key.month - 1] += month.total.seconds
        }
        return seconds.map(Self.minutes)
    }

    /// Rounded, and never zero once anything was heard
    private static func minutes(_ seconds: Int) -> Int {
        seconds > 0 ? max(1, (seconds + 30) / 60) : 0
    }

    @discardableResult
    private mutating func add(_ id: String, _ song: Song, _ tally: Tally, in key: ReplayMonth) -> Bool {
        guard tally.plays > 0 || tally.seconds > 0 else { return false }
        var found = months.firstIndex { $0.key == key }
        if found == nil, tally.plays > 0 {
            // A clock set back can bring an earlier month
            let at = months.firstIndex { $0.key < key } ?? months.count
            months.insert(Month(key: key, songs: [:]), at: at)
            found = at
        }
        guard let index = found else { return false }
        months[index].total += tally
        // A dropped song's time counts in the total alone
        guard tally.plays > 0 || months[index].songs[id] != nil else { return true }
        months[index].songs[id, default: Tally()] += tally
        tracks[id] = song
        // Spares the new song, or a full month never takes one
        if months[index].songs.count > Self.songLimit,
           let least = months[index].songs.lazy.filter({ $0.key != id }).min(by: { $0.value < $1.value }) {
            months[index].songs[least.key] = nil
            forgetIfUnheld(least.key)
        }
        if months.count > Self.monthLimit {
            for dropped in months.removeLast().songs.keys { forgetIfUnheld(dropped) }
        }
        return true
    }

    private mutating func forgetIfUnheld(_ id: String) {
        if !months.contains(where: { $0.songs[id] != nil }) { tracks[id] = nil }
    }

    /// Ties to the longer heard, then by name for a stable order
    private static func top<Item>(_ ranked: some Sequence<Ranked<Item>>, _ count: Int, name: (Item) -> String) -> [Ranked<Item>] {
        Array(ranked.sorted { $0.tally != $1.tally ? $0.tally > $1.tally : name($0.item) < name($1.item) }.prefix(count))
    }
}

// Apart, so the memberwise init stays
extension ReplayStats.Month {
    /// Older files lack totals, so the songs are summed
    init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        let songs = try file.decode([String: ReplayStats.Tally].self, forKey: .songs)
        let total = try file.decodeIfPresent(ReplayStats.Tally.self, forKey: .total)
        self.init(key: try file.decode(ReplayMonth.self, forKey: .key), songs: songs, total: total ?? songs.values.reduce(into: ReplayStats.Tally()) { $0 += $1 })
    }
}
