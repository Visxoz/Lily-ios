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
    /// Artist portraits when known, filled in lazily on Replay
    public private(set) var artists: [Card]
    public let albums: [Card]
    /// The range reaches past the days whose songs are kept, so only `minutes` is known
    public let partial: Bool

    /// Returns a copy with missing artist portraits filled, nil when nothing changed
    public func applyingArtistThumbnails(_ lookup: (String) -> String?) -> ReplaySummary? {
        var copy = self
        var changed = false
        for index in copy.artists.indices where copy.artists[index].thumbnail == nil {
            guard let url = lookup(copy.artists[index].id) else { continue }
            copy.artists[index].thumbnail = url
            changed = true
        }
        return changed ? copy : nil
    }
}

/// On-device listening per month, artists and albums worked out from songs
public struct ReplayStats: Codable, Sendable {
    static let monthLimit = 36
    static let songLimit = 300
    /// Days whose songs are kept, counted back from the newest
    static let dayLimit = 100
    /// Upper bound for cached artist portraits so replay.json stays small
    static let artistThumbnailLimit = 500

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

        /// False when some time predates days being kept, so it sits in `total` alone
        var hasDayDetail: Bool { days.reduce(0, +) >= total.seconds }
    }

    /// A day's songs, uncapped as a day can't hold many, `total` matching the month's seconds means nothing is missing
    struct Day: Codable, Sendable {
        /// From `dayNumber`
        var key: Int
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

    /// Filed by the phone's calendar as it was heard, so it goes in the same again whatever the time zone since
    package struct Listen: Codable, Sendable {
        let id: String
        let song: Song
        let tally: Tally
        let date: Date
        let month: ReplayMonth
        let day: Int?
        let hour: Int?
        /// From `dayNumber`
        let number: Int?

        package init(_ track: Track, plays: Int, seconds: Double, at date: Date, calendar: Calendar) {
            let parts = calendar.dateComponents([.year, .month, .day, .hour], from: date)
            id = track.id
            song = Song(track)
            tally = Tally(plays: plays, seconds: Int(seconds.rounded()))
            self.date = date
            month = ReplayMonth(parts)
            day = parts.day
            hour = parts.hour
            number = ReplayStats.dayNumber(year: parts.year, month: parts.month, day: parts.day, calendar: calendar)
        }
    }

    struct Ranked<Item> {
        var item: Item
        var tally = Tally()
    }

    /// Keeps the artist's strongest song's channel ID so dual-channel artists resolve deterministically
    struct ArtistEntry {
        var artist: ArtistRef
        var tally: Tally
        var bestChannelSong: SongRank?
    }

    /// Newest first
    private(set) var months: [Month] = []
    /// Newest first, the last `dayLimit` days at most
    private(set) var daily: [Day] = []
    private(set) var tracks: [String: Song] = [:]
    /// Resolved artist portrait URLs keyed by channel ID so Replay works offline
    private(set) var artistThumbnails: [String: String] = [:]
    /// When Lily's own plays began, nil before the first
    private(set) var since: Date?
    /// Spans already imported, so a file read again adds nothing
    var imports: [Imported] = []
    /// Ties `replay-recent.json` to the file it follows, only ever set in the file
    package var batch: UUID?

    package init() {}

    public var isEmpty: Bool { months.isEmpty }
    package var hasArtistThumbnails: Bool { !artistThumbnails.isEmpty }

    public func artistThumbnail(for id: String) -> String? {
        artistThumbnails[id]
    }

    /// Validated artist portraits not already kept, so callers can skip mutating when nothing changed
    package func newArtistThumbnails(_ entries: [String: String]) -> [(id: String, url: String)] {
        var updates: [(id: String, url: String)] = []
        updates.reserveCapacity(entries.count)
        for (id, raw) in entries where !id.isEmpty && id.isYouTubeIDText {
            guard let url = Thumbnail.allowedPortrait(raw), artistThumbnails[id] != url else { continue }
            updates.append((id, url))
        }
        return updates
    }

    /// Saves validated artist portraits and enforces the cache cap, false when nothing changed
    @discardableResult
    mutating func storeArtistThumbnails(_ entries: [String: String]) -> Bool {
        let updates = newArtistThumbnails(entries)
        guard !updates.isEmpty else { return false }
        return applyArtistThumbnails(updates)
    }

    @discardableResult
    package mutating func applyArtistThumbnails(_ updates: [(id: String, url: String)]) -> Bool {
        let before = artistThumbnails.count >= Self.artistThumbnailLimit ? artistThumbnails : nil
        for (id, url) in updates { artistThumbnails[id] = url }
        if artistThumbnails.count > Self.artistThumbnailLimit {
            trimArtistThumbnails(keeping: Set(updates.map(\.id)))
        }
        if let before { return artistThumbnails != before }
        return true
    }

    private mutating func trimArtistThumbnails(keeping fresh: Set<String>) {
        guard artistThumbnails.count > Self.artistThumbnailLimit else { return }
        var playsByArtist: [String: Int] = [:]
        playsByArtist.reserveCapacity(artistThumbnails.count)
        let songPlays = playsByID()
        for (songId, song) in tracks {
            guard let artists = song.artists else { continue }
            let count = max(songPlays[songId] ?? 0, 1)
            for artist in artists {
                if let id = artist.id { playsByArtist[id, default: 0] += count }
            }
        }
        // Evict unreferenced artists first, then lowest-play artists, keeping top artists cached
        let excess = artistThumbnails.count - Self.artistThumbnailLimit
        let ordered = artistThumbnails.keys.sorted { a, b in
            let aPlays = playsByArtist[a] ?? 0
            let bPlays = playsByArtist[b] ?? 0
            if (aPlays > 0) != (bPlays > 0) { return aPlays == 0 }
            if aPlays != bPlays { return aPlays < bPlays }
            let aFresh = fresh.contains(a)
            let bFresh = fresh.contains(b)
            if aFresh != bFresh { return !aFresh }
            return a < b
        }
        for id in ordered.prefix(excess) {
            artistThumbnails.removeValue(forKey: id)
        }
    }

    /// Copies already-validated portraits from another stats copy, used when an off-main import lands
    package mutating func mergeArtistThumbnails(from other: ReplayStats) {
        _ = storeArtistThumbnails(other.artistThumbnails)
    }

    /// Zero `plays` adds time to one counted, false when nothing changed
    @discardableResult
    package mutating func add(_ listen: Listen) -> Bool {
        guard add(listen.id, listen.song, listen.tally, in: listen.month, day: listen.day, hour: listen.hour) else { return false }
        since = min(since ?? listen.date, listen.date)
        if let number = listen.number { addDay(listen.tally, songs: [listen.id: listen.tally], on: number) { _ in listen.song } }
        return true
    }

    /// Plays recorded before the saved file was read
    package mutating func merge(_ newer: ReplayStats) {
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
        _ = storeArtistThumbnails(newer.artistThumbnails)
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
        var total = Tally()
        var first: [String: Tally] = [:]
        var estimated = 0
        for month in months where period.contains(month.key) {
            total += month.total
            estimated += month.songs.count
            if first.isEmpty { first = month.songs }
        }
        // The current month is Replay's opening view, its per-song totals are already complete
        if estimated == first.count { return (first, total) }
        var songs: [String: Tally] = [:]
        songs.reserveCapacity(min(estimated, tracks.count))
        for month in months where period.contains(month.key) {
            for (id, tally) in month.songs { songs[id, default: Tally()] += tally }
        }
        return (songs, total)
    }

    /// Ranks songs heard over a period into the lists
    func summary(_ songs: [String: Tally], total: Tally, top count: Int) -> ReplaySummary {
        var heard: [Ranked<(id: String, title: String)>] = []
        heard.reserveCapacity(songs.count)
        var albums: [String: Ranked<Song>] = [:]
        albums.reserveCapacity(min(songs.count, 512))
        var artists: [String: ArtistEntry] = [:]
        artists.reserveCapacity(min(songs.count, 512))
        for (id, tally) in songs {
            guard let song = tracks[id] else { continue }
            heard.append(Ranked(item: (id: id, title: song.title), tally: tally))
            if let album = song.album { albums[album.id, default: Ranked(item: song)].tally += tally }
            Self.addArtists(of: song, songId: id, tally: tally, to: &artists)
        }
        let top = Self.top(heard, count) { ($0.title, $0.id) < ($1.title, $1.id) }
        return ReplaySummary(
            minutes: Self.minutes(total.seconds),
            plays: total.plays,
            songs: top.compactMap { tracks[$0.item.id]?.track(id: $0.item.id) },
            artists: Self.top(
                artists.values.lazy.compactMap { $0.artist.id != nil ? Ranked(item: $0.artist, tally: $0.tally) : nil },
                count,
                name: \.name
            ).compactMap { ranked in
                ranked.item.id.map {
                    Card(
                        kind: .artist, id: $0, title: ranked.item.name,
                        subtitle: Formatting.plays(ranked.tally.plays),
                        thumbnail: artistThumbnails[$0]
                    )
                }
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

    /// Folds one song's artists by lowercased name, picking the strongest song's channel ID deterministically
    static func addArtists(of song: Song, songId: String, tally: Tally, to artists: inout [String: ArtistEntry]) {
        let rank = SongRank(tally: tally, id: songId)
        uniqueArtists(of: song).forEach { key, artist in
            if let index = artists.index(forKey: key) {
                artists.values[index].tally += tally
                if artist.id != nil, artists.values[index].bestChannelSong.map({ rank.beats($0) }) ?? true {
                    artists.values[index].artist = artist
                    artists.values[index].bestChannelSong = rank
                }
            } else {
                artists[key] = ArtistEntry(
                    artist: artist, tally: tally, bestChannelSong: artist.id != nil ? rank : nil
                )
            }
        }
    }

    /// By name, as some rows lack an ID, taking the strongest song's ID
    func artists(_ songs: [String: Tally]) -> [String: Ranked<ArtistRef>] {
        var collected: [String: ArtistEntry] = [:]
        collected.reserveCapacity(min(songs.count, 512))
        for (id, tally) in songs {
            guard let song = tracks[id] else { continue }
            Self.addArtists(of: song, songId: id, tally: tally, to: &collected)
        }
        return collected.mapValues { Ranked(item: $0.artist, tally: $0.tally) }
    }

    /// Those with no ID anywhere left out, as they open no page
    func topArtists(_ songs: [String: Tally], _ count: Int) -> [Ranked<ArtistRef>] {
        Self.top(artists(songs).values.lazy.filter { $0.item.id != nil }, count, name: \.name)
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
            if !month.hasDayDetail { return nil }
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
        if calendar.identifier == .gregorian, (1...12).contains(month.month) {
            return month.month == 12
                ? ReplayMonth(year: month.year + 1, month: 1)
                : ReplayMonth(year: month.year, month: month.month + 1)
        }
        return calendar.date(from: DateComponents(year: month.year, month: month.month))
            .flatMap { calendar.date(byAdding: .month, value: 1, to: $0) }
            .map { ReplayMonth($0, calendar: calendar) }
    }

    /// Most played over all time, by ID on a tie so each call keeps the same songs
    public func mostPlayed(top count: Int) -> [Track] {
        guard count > 0 else { return [] }
        // Sort only the ties that can reach the list, most songs have just a few plays
        var byPlays: [Int: [String]] = [:]
        for (id, plays) in playsByID() { byPlays[plays, default: []].append(id) }
        var songs: [Track] = []
        songs.reserveCapacity(min(count, tracks.count))
        for plays in byPlays.keys.sorted(by: >) {
            guard var ids = byPlays.removeValue(forKey: plays) else { continue }
            ids.sort()
            for id in ids {
                guard let song = tracks[id] else { continue }
                songs.append(song.track(id: id))
                if songs.count == count { return songs }
            }
        }
        return songs
    }

    /// Each song's plays over every month kept
    func playsByID() -> [String: Int] {
        var plays: [String: Int] = [:]
        plays.reserveCapacity(tracks.count)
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
        // Spares the new song, or a full month never takes one, ties by ID so listens read back drop the same one
        if months[index].songs.count > Self.songLimit,
           let least = months[index].songs.lazy.filter({ $0.key != id }).min(by: { $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value }) {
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

    /// Up to 1.1.0 days were numbered one higher in zones behind UTC, so lowers them all when the months' seconds
    /// say so, false when nothing changed
    @discardableResult
    package mutating func repairDayKeys(calendar: Calendar) -> Bool {
        guard !daily.isEmpty else { return false }
        let epoch = Self.DayEpoch(calendar)
        var seconds: [Int: Int] = [:]
        for month in months {
            guard let first = epoch.dayNumber(year: month.key.year, month: month.key.month, day: 1) else { continue }
            for (index, heard) in month.days.enumerated() where heard > 0 { seconds[first + index] = heard }
        }
        // Wraps, as a damaged backup can hold any key
        let high = daily.count(where: { seconds[$0.key &- 1] == $0.total.seconds })
        guard high > daily.count(where: { seconds[$0.key] == $0.total.seconds }) else { return false }
        for index in daily.indices { daily[index].key &-= 1 }
        return true
    }

    /// Dropped songs still count towards the month and may be held by individual days.
    mutating func retainSongs(_ ids: Set<String>, at index: Int) {
        for id in months[index].songs.keys where !ids.contains(id) {
            months[index].songs[id] = nil
            forgetIfUnheld(id)
        }
    }

    private mutating func forgetIfUnheld(_ id: String) {
        if !months.contains(where: { $0.songs[id] != nil }), !daily.contains(where: { $0.songs[id] != nil }) { tracks[id] = nil }
    }

    /// Ties to the longer heard, then by name for a stable order
    static func top<Item>(_ ranked: some Sequence<Ranked<Item>>, _ count: Int, name: (Item) -> String) -> [Ranked<Item>] {
        top(ranked, count) { name($0) < name($1) }
    }

    /// Ties to the longer heard, then by `comesBefore` only when tallies match so non-ties allocate nothing
    static func top<Item>(
        _ ranked: some Sequence<Ranked<Item>>,
        _ count: Int,
        by comesBefore: (Item, Item) -> Bool
    ) -> [Ranked<Item>] {
        guard count > 0 else { return [] }
        func beats(_ candidate: Ranked<Item>, _ existing: Ranked<Item>) -> Bool {
            if candidate.tally != existing.tally { return candidate.tally > existing.tally }
            return comesBefore(candidate.item, existing.item)
        }
        if count == 1 {
            var best: Ranked<Item>?
            for entry in ranked {
                if let current = best, !beats(entry, current) { continue }
                best = entry
            }
            return best.map { [$0] } ?? []
        }
        if count <= 64 {
            var best: [Ranked<Item>] = []
            best.reserveCapacity(count)
            for entry in ranked {
                var at: Int
                if best.count == count {
                    guard beats(entry, best[count - 1]) else { continue }
                    at = count - 1
                } else {
                    best.append(entry)
                    at = best.count - 1
                }
                while at > 0, beats(entry, best[at - 1]) {
                    best[at] = best[at - 1]
                    at -= 1
                }
                best[at] = entry
            }
            return best
        }
        return Array(ranked.sorted(by: beats).prefix(count))
    }
}

extension ReplayStats {
    /// Files from before imports hold Lily's own plays alone, so those began with the oldest month
    public init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        // A damaged backup's months, whose days would overflow, are left out
        months = try file.decode([Month].self, forKey: .months)
            .filter { (1...9_999).contains($0.key.year) && (1...13).contains($0.key.month) }
        tracks = try file.decode([String: Song].self, forKey: .tracks)
        imports = try file.decodeIfPresent([Imported].self, forKey: .imports) ?? []
        daily = try file.decodeIfPresent([Day].self, forKey: .daily) ?? []
        let oldest = file.contains(.imports) ? nil : months.last.flatMap { Calendar.autoupdatingCurrent.date(from: DateComponents(year: $0.key.year, month: $0.key.month)) }
        since = try file.decodeIfPresent(Date.self, forKey: .since) ?? oldest
        batch = try? file.decodeIfPresent(UUID.self, forKey: .batch)
        let savedThumbnails = try file.decodeIfPresent([String: String].self, forKey: .artistThumbnails) ?? [:]
        _ = storeArtistThumbnails(savedThumbnails)
    }
}

/// Listens since replay.json was last written whole, counted only beside the one of the same batch
package struct ReplayRecent: Codable, Sendable {
    package let batch: UUID
    package var listens: [ReplayStats.Listen] = []

    package init(batch: UUID = UUID()) {
        self.batch = batch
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
            days: try file.decodeIfPresent([Int].self, forKey: .days)?.map(ReplayStats.Tally.bounded) ?? [],
            hours: try file.decodeIfPresent([Int].self, forKey: .hours)?.map(ReplayStats.Tally.bounded) ?? []
        )
    }
}

extension ReplayStats.Tally {
    /// Kept far inside Int, so a restored backup's counts can't overflow a sum
    static func bounded(_ count: Int) -> Int { min(max(count, 0), 1 << 40) }

    init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            plays: Self.bounded(try file.decode(Int.self, forKey: .plays)),
            seconds: Self.bounded(try file.decode(Int.self, forKey: .seconds))
        )
    }
}
