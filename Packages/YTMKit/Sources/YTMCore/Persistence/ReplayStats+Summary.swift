import Foundation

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

extension ReplayStats {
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
            artists: artistCards(artists, top: count),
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

    /// Those with no ID anywhere left out, as they open no page
    func artistCards(_ artists: [String: ArtistEntry], top count: Int) -> [Card] {
        Self.top(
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
        }
    }

    /// Folds one song's artists by lowercased name, picking the strongest song's channel ID deterministically
    static func addArtists(of song: Song, songId: String, tally: Tally, to artists: inout [String: ArtistEntry]) {
        let rank = SongRank(tally: tally, id: songId)
        uniqueArtists(of: song).forEach { key, artist in
            if let index = artists.index(forKey: key) {
                artists.values[index].tally += tally
                if artist.id != nil, rank.beats(artists.values[index].bestChannelSong) {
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
    func topArtist(_ songs: [String: Tally]) -> ArtistRef? {
        Self.top(artists(songs).values.lazy.filter { $0.item.id != nil }, 1, name: \.name).first?.item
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
              let top = topArtist(newest.songs)
        else { return nil }
        // By name as `artists` groups, so songs under two channel IDs stay one artist
        let name = top.name.lowercased()
        var run = 1
        for (newer, older) in zip(months, months.dropFirst()) {
            guard Self.month(after: older.key, calendar: calendar) == newer.key,
                  topArtist(older.songs)?.name.lowercased() == name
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
