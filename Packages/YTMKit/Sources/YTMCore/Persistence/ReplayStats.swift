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
        self.init(calendar.dateComponents([.year, .month], from: date))
    }

    init(_ parts: DateComponents) {
        self.init(year: parts.year ?? 0, month: parts.month ?? 1)
    }
}

public enum ReplayPeriod: Hashable, Sendable {
    case month(ReplayMonth)
    case year(Int)
    case allTime
    case days(ReplayDays)

    /// Whole months only, as a range of days goes by its days
    func contains(_ month: ReplayMonth) -> Bool {
        switch self {
        case .month(let only): month == only
        case .year(let year): month.year == year
        case .allTime: true
        case .days: false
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
    /// The range reaches past the days whose songs are kept, so only `minutes` is known
    public let partial: Bool
}

/// On-device listening per month, artists and albums worked out from songs
public struct ReplayStats: Codable, Sendable {
    static let monthLimit = 36
    static let songLimit = 300
    /// Days whose songs are kept, counted back from the newest
    static let dayLimit = 100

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
        /// Seconds by day of the month, empty in files from before days were kept
        var days: [Int] = []
        /// Seconds by hour of the day, as for days
        var hours: [Int] = []
    }

    /// A day's songs, uncapped as a day can't hold many, `total` matching the month's seconds means nothing is missing
    struct Day: Codable, Sendable {
        /// From `dayNumber`
        let key: Int
        var songs: [String: Tally] = [:]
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

    struct Ranked<Item> {
        var item: Item
        var tally = Tally()
    }

    /// Newest first
    private(set) var months: [Month] = []
    /// Newest first, the last `dayLimit` days at most
    private(set) var daily: [Day] = []
    private(set) var tracks: [String: Song] = [:]
    /// When Lily's own plays began, nil before the first
    private(set) var since: Date?
    /// Spans already imported, so a file read again adds nothing
    var imports: [Imported] = []

    public init() {}

    public var isEmpty: Bool { months.isEmpty }

    /// Zero `plays` adds time to one counted, false when nothing changed
    @discardableResult
    public mutating func add(_ track: Track, plays: Int, seconds: Double, at date: Date, calendar: Calendar) -> Bool {
        let parts = calendar.dateComponents([.year, .month, .day, .hour], from: date)
        let song = Song(track)
        let tally = Tally(plays: plays, seconds: Int(seconds.rounded()))
        let changed = add(track.id, song, tally, in: ReplayMonth(parts), day: parts.day, hour: parts.hour)
        guard changed else { return false }
        since = min(since ?? date, date)
        if let key = Self.dayNumber(year: parts.year, month: parts.month, day: parts.day, calendar: calendar) {
            addDay(tally, songs: [track.id: tally], on: key) { _ in song }
        }
        return true
    }

    /// Plays recorded before the saved file was read
    public mutating func merge(_ newer: ReplayStats) {
        if let theirs = newer.since { since = min(since ?? theirs, theirs) }
        for month in newer.months {
            for (id, tally) in month.songs {
                if let song = newer.tracks[id] { add(id, song, tally, in: month.key) }
            }
            if let index = monthIndex(month.key, making: false) { addTime(days: month.days, hours: month.hours, at: index) }
        }
        for day in newer.daily {
            addDay(day.total, songs: day.songs, on: day.key) { newer.tracks[$0] }
        }
    }

    /// Time into the month at `index`, `total` only for plays no song holds
    mutating func addTime(_ total: Tally = Tally(), days: [Int], hours: [Int], at index: Int) {
        months[index].total += total
        for (day, seconds) in days.enumerated() { Self.add(seconds, day: day + 1, to: &months[index].days) }
        for (hour, seconds) in hours.enumerated() { Self.add(seconds, hour: hour, to: &months[index].hours) }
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
        if case .days(let days) = period { return summary(of: days, top: count) }
        let heard = songs(of: period)
        return summary(heard.songs, total: heard.total, top: count)
    }

    /// Each song's tally over the whole months in `period`
    func songs(of period: ReplayPeriod) -> (songs: [String: Tally], total: Tally) {
        var songs: [String: Tally] = [:]
        var total = Tally()
        for month in months where period.contains(month.key) {
            total += month.total
            for (id, tally) in month.songs { songs[id, default: Tally()] += tally }
        }
        return (songs, total)
    }

    /// Ranks songs heard over a period into the lists
    func summary(_ songs: [String: Tally], total: Tally, top count: Int) -> ReplaySummary {
        var heard: [Ranked<(id: String, song: Song)>] = []
        var albums: [String: Ranked<Song>] = [:]
        for (id, tally) in songs {
            guard let song = tracks[id] else { continue }
            heard.append(Ranked(item: (id: id, song: song), tally: tally))
            if let album = song.album { albums[album.id, default: Ranked(item: song)].tally += tally }
        }
        let top = Self.top(heard, count) { $0.song.title }
        return ReplaySummary(
            minutes: Self.minutes(total.seconds),
            plays: total.plays,
            songs: top.map { $0.item.song.track(id: $0.item.id) },
            topSongPlays: top.first?.tally.plays ?? 0,
            artists: topArtists(songs, count).compactMap { ranked in
                ranked.item.id.map { Card(kind: .artist, id: $0, title: ranked.item.name, subtitle: Formatting.plays(ranked.tally.plays)) }
            },
            albums: Self.top(albums.values, count) { $0.album?.name ?? "" }.compactMap { ranked in
                ranked.item.album.map { album in
                    Card(
                        kind: .album, id: album.id, title: album.name, subtitle: Formatting.plays(ranked.tally.plays),
                        thumbnail: ranked.item.thumbnail.map { Thumbnail.resized($0, edge: Thumbnail.card) }
                    )
                }
            },
            partial: false
        )
    }

    /// By name, as some rows lack an ID, taking any song's ID
    func artists(_ songs: [String: Tally]) -> [String: Ranked<ArtistRef>] {
        var artists: [String: Ranked<ArtistRef>] = [:]
        for (id, tally) in songs {
            for artist in tracks[id]?.artists ?? [] {
                let key = artist.name.lowercased()
                if let index = artists.index(forKey: key) {
                    artists.values[index].tally += tally
                    if artists.values[index].item.id == nil, artist.id != nil {
                        artists.values[index].item = artist
                    }
                } else {
                    artists[key] = Ranked(item: artist, tally: tally)
                }
            }
        }
        return artists
    }

    /// Those with no ID anywhere left out, as they open no page
    func topArtists(_ songs: [String: Tally], _ count: Int) -> [Ranked<ArtistRef>] {
        Self.top(artists(songs).values.filter { $0.item.id != nil }, count, name: \.name)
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

    /// Seven, the calendar's first weekday first, from the days kept in each month
    public func minutesByWeekday(of period: ReplayPeriod, calendar: Calendar) -> [Int] {
        var seconds = Array(repeating: 0, count: 7)
        for month in months where !month.days.isEmpty {
            let kept: ClosedRange<Int>
            if case .days(let range) = period {
                guard let slot = range.slots.first(where: { $0.month == month.key }) else { continue }
                kept = slot.days
            } else {
                guard period.contains(month.key) else { continue }
                kept = 1...31
            }
            guard let first = calendar.date(from: DateComponents(year: month.key.year, month: month.key.month)) else { continue }
            // Where the first falls in the week, so the calendar is asked once a month
            let offset = calendar.component(.weekday, from: first) - calendar.firstWeekday + 7
            for (index, heard) in month.days.enumerated() where kept.contains(index + 1) { seconds[(offset + index) % 7] += heard }
        }
        return seconds.map(Self.minutes)
    }

    /// Shorter or quieter, a comparison swings wildly
    static let changeMinimumDays = 7
    static let changeMinimumSeconds = 30 * 60

    /// The period's whole days up to yesterday against as many days just before, nil when either is too little or the earlier is cut short
    public func change(of period: ReplayPeriod, now: Date, calendar: Calendar) -> (change: Double, days: Int)? {
        let opening: Date?
        let closing: Date?
        switch period {
        case .month(let month):
            opening = calendar.date(from: DateComponents(year: month.year, month: month.month))
            closing = opening.flatMap { calendar.date(byAdding: .month, value: 1, to: $0) }
        case .year(let year):
            opening = calendar.date(from: DateComponents(year: year))
            closing = opening.flatMap { calendar.date(byAdding: .year, value: 1, to: $0) }
        case .days(let range):
            opening = range.from
            closing = calendar.date(byAdding: .day, value: 1, to: range.through)
        case .allTime:
            return nil
        }
        // Today is still going, so it would read as a drop
        guard let start = opening, let until = closing.map({ min($0, calendar.startOfDay(for: now)) }),
              let days = calendar.dateComponents([.day], from: start, to: until).day, days >= Self.changeMinimumDays,
              let earlier = calendar.date(byAdding: .day, value: -days, to: start),
              // Lily's own plays alone, as import spans split on any quiet day so can't show the window is whole
              let began = since, began <= earlier
        else { return nil }
        let oldest = ReplayMonth(earlier, calendar: calendar)
        let latest = ReplayMonth(until.addingTimeInterval(-1), calendar: calendar)
        // At the cap, older months may have gone
        if months.count >= Self.monthLimit, let last = months.last?.key, last > oldest { return nil }
        let epoch = Self.DayEpoch(calendar)
        let parts = calendar.dateComponents([.year, .month, .day], from: start)
        guard let first = epoch.dayNumber(year: parts.year, month: parts.month, day: parts.day) else { return nil }
        let before = (first - days)..<first
        let during = first..<(first + days)
        var seconds = (before: 0, during: 0)
        for month in months where oldest <= month.key && month.key <= latest {
            // Time from before days were kept is in the month's total alone
            if month.days.reduce(0, +) < month.total.seconds { return nil }
            guard let day = epoch.dayNumber(year: month.key.year, month: month.key.month, day: 1) else { continue }
            for (index, heard) in month.days.enumerated() {
                if before.contains(day + index) {
                    seconds.before += heard
                } else if during.contains(day + index) {
                    seconds.during += heard
                }
            }
        }
        guard seconds.before >= Self.changeMinimumSeconds, seconds.during > 0 else { return nil }
        return (Double(seconds.during - seconds.before) / Double(seconds.before), days)
    }

    /// Months in a row up to the newest kept with the same top artist, nil under two or once the newest is before last month
    func topArtistRun(now: Date, calendar: Calendar) -> (name: String, months: Int)? {
        let current = ReplayMonth(now, calendar: calendar)
        guard let newest = months.first, newest.key == current || Self.month(after: newest.key, calendar: calendar) == current,
              let top = topArtists(newest.songs, 1).first?.item
        else { return nil }
        // By name as `artists` groups, so songs under two channel IDs stay one artist
        let name = top.name.lowercased()
        var run = 1
        for (newer, older) in zip(months, months.dropFirst()) {
            guard Self.month(after: older.key, calendar: calendar) == newer.key,
                  topArtists(older.songs, 1).first?.item.name.lowercased() == name
            else { break }
            run += 1
        }
        return run > 1 ? (top.name, run) : nil
    }

    /// By the calendar, as some years have thirteen months
    static func month(after month: ReplayMonth, calendar: Calendar) -> ReplayMonth? {
        calendar.date(from: DateComponents(year: month.year, month: month.month))
            .flatMap { calendar.date(byAdding: .month, value: 1, to: $0) }
            .map { ReplayMonth($0, calendar: calendar) }
    }

    /// Most played over all time, by ID on a tie so each call keeps the same songs
    public func mostPlayed(top count: Int) -> [Track] {
        guard count > 0 else { return [] }
        let plays = playsByID()
        if count <= 64 {
            var best: [(id: String, plays: Int)] = []
            best.reserveCapacity(count)
            for (id, total) in plays where tracks[id] != nil {
                if best.count == count {
                    let worst = best[count - 1]
                    if total < worst.plays || (total == worst.plays && !(id < worst.id)) { continue }
                    var at = count - 1
                    while at > 0 {
                        let prev = best[at - 1]
                        if !(total != prev.plays ? total > prev.plays : id < prev.id) { break }
                        best[at] = prev
                        at -= 1
                    }
                    best[at] = (id, total)
                } else {
                    best.append((id, total))
                    var at = best.count - 1
                    while at > 0 {
                        let prev = best[at - 1]
                        if !(total != prev.plays ? total > prev.plays : id < prev.id) { break }
                        best[at] = prev
                        at -= 1
                    }
                    best[at] = (id, total)
                }
            }
            return best.compactMap { tracks[$0.id]?.track(id: $0.id) }
        }
        let ranked = plays.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        return Array(ranked.lazy.compactMap { id, _ in tracks[id]?.track(id: id) }.prefix(count))
    }

    /// Each song's plays over every month kept
    func playsByID() -> [String: Int] {
        var plays: [String: Int] = [:]
        for month in months {
            for (id, tally) in month.songs { plays[id, default: 0] += tally.plays }
        }
        return plays
    }

    /// Rounded, and never zero once anything was heard
    static func minutes(_ seconds: Int) -> Int {
        seconds > 0 ? max(1, (seconds + 30) / 60) : 0
    }

    /// Into the slot for a day of the month counted from one
    static func add(_ seconds: Int, day: Int, to days: inout [Int]) {
        add(seconds, at: day - 1, to: &days, count: 31)
    }

    static func add(_ seconds: Int, hour: Int, to hours: inout [Int]) {
        add(seconds, at: hour, to: &hours, count: 24)
    }

    /// Grows `slots` to reach `index`, one past `count` is a calendar or file gone wrong
    private static func add(_ seconds: Int, at index: Int, to slots: inout [Int], count: Int) {
        guard seconds > 0, (0..<count).contains(index) else { return }
        if slots.count <= index { slots += repeatElement(0, count: index + 1 - slots.count) }
        slots[index] += seconds
    }

    /// Makes the month if asked, nil when it would be past the limit
    mutating func monthIndex(_ key: ReplayMonth, making: Bool) -> Int? {
        if let found = months.firstIndex(where: { $0.key == key }) { return found }
        guard making else { return nil }
        // A clock set back can bring an earlier month
        let at = months.firstIndex { $0.key < key } ?? months.count
        months.insert(Month(key: key, songs: [:]), at: at)
        guard months.count > Self.monthLimit else { return at }
        for dropped in months.removeLast().songs.keys { forgetIfUnheld(dropped) }
        return at < months.count ? at : nil
    }

    @discardableResult
    mutating func add(_ id: String, _ song: Song, _ tally: Tally, in key: ReplayMonth, day: Int? = nil, hour: Int? = nil) -> Bool {
        guard tally.plays > 0 || tally.seconds > 0, let index = monthIndex(key, making: tally.plays > 0) else { return false }
        months[index].total += tally
        if let day { Self.add(tally.seconds, day: day, to: &months[index].days) }
        if let hour { Self.add(tally.seconds, hour: hour, to: &months[index].hours) }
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
        return true
    }

    /// Into a day's songs once its month took the time, so the day's total keeps matching the month's seconds
    mutating func addDay(_ total: Tally, songs: [String: Tally], on key: Int, records: (String) -> Song?) {
        guard total.plays > 0 || total.seconds > 0 else { return }
        let oldest = max(daily.first?.key ?? key, key) - Self.dayLimit
        // Too far back to keep, the month's seconds alone tell of it
        guard key > oldest else { return }
        let index: Int
        if let found = daily.firstIndex(where: { $0.key == key }) {
            index = found
        } else {
            index = daily.firstIndex { $0.key < key } ?? daily.count
            daily.insert(Day(key: key), at: index)
        }
        daily[index].total += total
        for (id, tally) in songs where tally.plays > 0 || daily[index].songs[id] != nil {
            guard let song = records(id) else { continue }
            daily[index].songs[id, default: Tally()] += tally
            tracks[id] = song
        }
        while let last = daily.last, last.key <= oldest {
            daily.removeLast()
            for id in last.songs.keys { forgetIfUnheld(id) }
        }
    }

    private mutating func forgetIfUnheld(_ id: String) {
        if !months.contains(where: { $0.songs[id] != nil }), !daily.contains(where: { $0.songs[id] != nil }) { tracks[id] = nil }
    }

    /// Ties to the longer heard, then by name for a stable order
    static func top<Item>(_ ranked: some Sequence<Ranked<Item>>, _ count: Int, name: (Item) -> String) -> [Ranked<Item>] {
        guard count > 0 else { return [] }
        if count == 1 {
            var best: (entry: Ranked<Item>, name: String)?
            for entry in ranked {
                if let current = best {
                    if entry.tally < current.entry.tally { continue }
                    if entry.tally > current.entry.tally {
                        best = (entry, name(entry.item))
                    } else {
                        let candidateName = name(entry.item)
                        if candidateName < current.name { best = (entry, candidateName) }
                    }
                } else {
                    best = (entry, name(entry.item))
                }
            }
            return best.map { [$0.entry] } ?? []
        }
        if count <= 64 {
            var best: [(entry: Ranked<Item>, name: String)] = []
            best.reserveCapacity(count)
            for entry in ranked {
                if best.count == count {
                    let worst = best[count - 1]
                    if entry.tally < worst.entry.tally { continue }
                    let candidateName = name(entry.item)
                    if entry.tally == worst.entry.tally, !(candidateName < worst.name) { continue }
                    var at = count - 1
                    while at > 0 {
                        let prev = best[at - 1]
                        let beats = entry.tally != prev.entry.tally ? entry.tally > prev.entry.tally : candidateName < prev.name
                        if !beats { break }
                        best[at] = prev
                        at -= 1
                    }
                    best[at] = (entry, candidateName)
                } else {
                    let candidateName = name(entry.item)
                    best.append((entry, candidateName))
                    var at = best.count - 1
                    while at > 0 {
                        let prev = best[at - 1]
                        let beats = entry.tally != prev.entry.tally ? entry.tally > prev.entry.tally : candidateName < prev.name
                        if !beats { break }
                        best[at] = prev
                        at -= 1
                    }
                    best[at] = (entry, candidateName)
                }
            }
            return best.map(\.entry)
        }
        return Array(ranked.sorted { $0.tally != $1.tally ? $0.tally > $1.tally : name($0.item) < name($1.item) }.prefix(count))
    }
}

extension ReplayStats {
    /// Files from before imports hold Lily's own plays alone, so those began with the oldest month
    public init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        months = try file.decode([Month].self, forKey: .months)
        tracks = try file.decode([String: Song].self, forKey: .tracks)
        imports = try file.decodeIfPresent([Imported].self, forKey: .imports) ?? []
        daily = try file.decodeIfPresent([Day].self, forKey: .daily) ?? []
        let oldest = file.contains(.imports) ? nil : months.last.flatMap { Calendar.autoupdatingCurrent.date(from: DateComponents(year: $0.key.year, month: $0.key.month)) }
        since = try file.decodeIfPresent(Date.self, forKey: .since) ?? oldest
    }
}

// Apart, so the memberwise init stays
extension ReplayStats.Month {
    /// Older files lack totals, so the songs are summed
    init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        let songs = try file.decode([String: ReplayStats.Tally].self, forKey: .songs)
        let total = try file.decodeIfPresent(ReplayStats.Tally.self, forKey: .total)
        self.init(
            key: try file.decode(ReplayMonth.self, forKey: .key), songs: songs, total: total ?? songs.values.reduce(into: ReplayStats.Tally()) { $0 += $1 },
            days: try file.decodeIfPresent([Int].self, forKey: .days) ?? [], hours: try file.decodeIfPresent([Int].self, forKey: .hours) ?? []
        )
    }
}
