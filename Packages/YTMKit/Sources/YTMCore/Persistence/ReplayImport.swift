import Foundation

extension ReplayStats {
    /// A span of one source's plays already added
    struct Imported: Codable, Sendable {
        let source: HistorySource
        let from: Date
        let to: Date
    }

    /// Silence that starts a new span, so a file picked later can fill the gap
    private static let spanGap: TimeInterval = 86_400
    /// Other apps time the same play a little apart
    private static let spanSlack: TimeInterval = 300

    /// Where Last.fm's scrobbles are worth asking for, the months Replay keeps up to Lily's own plays
    public func scrobbleWindow(now: Date, calendar: Calendar) -> DateInterval? {
        let oldest = Self.oldestKept(now: now, calendar: calendar)
        // Only after scrobbles already imported
        let from = imports.lazy.filter { $0.source == .lastFM }.map(\.to).reduce(oldest) { max($0, $1) }
        let to = since ?? now
        return to > from ? DateInterval(start: from, end: to) : nil
    }

    /// The plays Replay would take, songs that could make a month's top first then most played
    public func importable(_ history: ListeningHistory, calendar: Calendar) -> ListeningHistory {
        guard let source = history.source else { return history }
        // Spotify and other players scrobble to Last.fm, so it and the rest never cover the same time
        let sortedSpans = imports
            .filter { $0.source == source || $0.source == .lastFM || source == .lastFM }
            .map { (from: $0.from - Self.spanSlack, to: $0.to + Self.spanSlack) }
            .sorted { $0.from < $1.from }
        var spans: [(from: Date, to: Date)] = []
        spans.reserveCapacity(sortedSpans.count)
        for span in sortedSpans {
            if let last = spans.last, span.from <= last.to {
                if span.to > last.to { spans[spans.count - 1].to = span.to }
            } else {
                spans.append(span)
            }
        }
        func covered(_ at: Date) -> Bool {
            var lo = 0, hi = spans.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if spans[mid].from <= at { lo = mid + 1 } else { hi = mid }
            }
            return lo > 0 && at <= spans[lo - 1].to
        }
        let cutoff = source.holdsLilyPlays ? since : nil
        var cachedMonth: (start: Date, end: Date, month: ReplayMonth)?
        var fresh: [(play: ListeningHistory.Play, month: ReplayMonth)] = []
        fresh.reserveCapacity(history.plays.count)
        for play in history.plays {
            guard cutoff.map({ play.at < $0 }) ?? true, !covered(play.at) else { continue }
            let month: ReplayMonth
            if let cached = cachedMonth, play.at >= cached.start, play.at < cached.end {
                month = cached.month
            } else {
                month = ReplayMonth(play.at, calendar: calendar)
                if let interval = calendar.dateInterval(of: .month, for: play.at) {
                    cachedMonth = (interval.start, interval.end, month)
                }
            }
            fresh.append((play, month))
        }
        // Only the newest months stay, as for Lily's own plays
        let kept = Set(Set(months.map(\.key)).union(fresh.map(\.month)).sorted(by: >).prefix(Self.monthLimit))
        let taken = fresh.filter { kept.contains($0.month) }
        var counts: [ReplayMonth: [Int: Int]] = [:]
        for (play, month) in taken { counts[month, default: [:]][play.song, default: 0] += 1 }
        var totals: [Int: Int] = [:]
        var tops = Set<Int>()
        for songs in counts.values {
            for (song, plays) in songs { totals[song, default: 0] += plays }
            tops.formUnion(songs.sorted { $0.value > $1.value }.prefix(Self.songLimit).map(\.key))
        }
        let ranked = totals.keys.sorted { a, b in
            (tops.contains(a) ? 1 : 0, totals[a, default: 0], -a) > (tops.contains(b) ? 1 : 0, totals[b, default: 0], -b)
        }
        let places = Dictionary(uniqueKeysWithValues: ranked.enumerated().map { ($1, $0) })
        return ListeningHistory(
            source: source, songs: ranked.map { history.songs[$0] },
            plays: taken.compactMap { play, _ in
                places[play.song].map { ListeningHistory.Play(song: $0, at: play.at, seconds: play.seconds) }
            },
            searched: min(tops.count, ImportRow.maxRows)
        )
    }

    /// Unmatched songs add plays and time to the month alone, false when nothing was new
    public mutating func add(_ history: ListeningHistory, songs found: [ImportRow: Track], calendar: Calendar) -> Bool {
        let history = importable(history, calendar: calendar)
        let times = history.plays.map(\.at).sorted()
        guard let source = history.source, var from = times.first else { return false }
        struct HeardDay {
            var total = Tally()
            var songs: [String: Tally] = [:]

            mutating func add(_ tally: Tally, id: String?) {
                total += tally
                if let id { songs[id, default: Tally()] += tally }
            }
        }
        struct Heard {
            var songs: [String: (song: Song, tally: Tally)] = [:]
            var unmatched = Tally()
            var days: [Int] = []
            var hours: [Int] = []
            /// By day of the month, recent days only
            var detail: [Int: HeardDay] = [:]

            mutating func add(_ tally: Tally, track: Track?, day: Int?, hour: Int?, detailed: Bool) {
                if let track {
                    songs[track.id, default: (Song(track), Tally())].tally += tally
                } else {
                    unmatched += tally
                }
                if let day {
                    ReplayStats.add(tally.seconds, day: day, to: &days)
                    if detailed { detail[day, default: HeardDay()].add(tally, id: track?.id) }
                }
                if let hour { ReplayStats.add(tally.seconds, hour: hour, to: &hours) }
            }
        }
        var heard: [ReplayMonth: Heard] = [:]
        // Takeout and Last.fm give no time, so a song not found takes the found ones' average
        let lengths = found.values.compactMap(\.duration)
        let average = lengths.isEmpty ? 0 : lengths.reduce(0, +) / lengths.count
        let foundByIndex = history.songs.map { found[$0] }
        // Older plays can't land in the days kept by song, so none are gathered for them
        let recent = times.last.flatMap { calendar.date(byAdding: .day, value: -Self.dayLimit, to: $0) } ?? from
        var cachedDay: (start: Date, end: Date, standard: Bool, month: ReplayMonth, day: Int)?
        for play in history.plays {
            let month: ReplayMonth
            let day: Int?
            let hour: Int?
            if let cached = cachedDay, play.at >= cached.start, play.at < cached.end {
                month = cached.month
                day = cached.day
                hour = cached.standard ? Int(play.at.timeIntervalSince(cached.start)) / 3600 : calendar.component(.hour, from: play.at)
            } else {
                let parts = calendar.dateComponents([.year, .month, .day, .hour], from: play.at)
                month = ReplayMonth(parts)
                day = parts.day
                hour = parts.hour
                if let day, let interval = calendar.dateInterval(of: .day, for: play.at) {
                    cachedDay = (interval.start, interval.end, interval.duration == 86_400, month, day)
                }
            }
            let track = foundByIndex[play.song]
            let tally = Tally(plays: 1, seconds: play.seconds.map { Int($0.rounded()) } ?? track?.duration ?? average)
            heard[month, default: Heard()].add(tally, track: track, day: day, hour: hour, detailed: play.at >= recent)
        }
        let epoch = Self.DayEpoch(calendar)
        // Newest month first so the oldest go, least played first as a full month spares the song just added
        for (key, var month) in heard.sorted(by: { $0.key > $1.key }) {
            if month.songs.count > Self.songLimit {
                let existing = monthIndex(key, making: false).map { months[$0].songs }
                let ranked = month.songs.sorted { $0.value.tally > $1.value.tally }
                var kept: [(key: String, value: (song: Song, tally: Tally))] = []
                kept.reserveCapacity(Self.songLimit)
                var newKept = 0
                for entry in ranked {
                    if existing?[entry.key] != nil {
                        kept.append(entry)
                    } else if newKept < Self.songLimit {
                        kept.append(entry)
                        newKept += 1
                    } else {
                        month.unmatched += entry.value.tally
                    }
                }
                for (id, song) in kept.reversed() { add(id, song.song, song.tally, in: key) }
            } else {
                for (id, song) in month.songs.sorted(by: { $0.value.tally < $1.value.tally }) { add(id, song.song, song.tally, in: key) }
            }
            guard let index = monthIndex(key, making: true) else { continue }
            addTime(month.unmatched, days: month.days, hours: month.hours, at: index)
            // A month's days run on from its first, so the calendar is asked once
            guard !month.detail.isEmpty, let first = epoch.dayNumber(year: key.year, month: key.month, day: 1) else { continue }
            for (day, detail) in month.detail {
                addDay(detail.total, songs: detail.songs, on: first + day - 1) { month.songs[$0]?.song }
            }
        }
        var to = from
        for at in times.dropFirst() {
            if at.timeIntervalSince(to) > Self.spanGap {
                imports.append(Imported(source: source, from: from, to: to))
                from = at
            }
            to = at
        }
        imports.append(Imported(source: source, from: from, to: to))
        // Once the months are full, spans before the oldest can't hold a play Replay would take
        if months.count == Self.monthLimit, let oldest = months.last,
           let start = calendar.date(from: DateComponents(year: oldest.key.year, month: oldest.key.month)) {
            imports.removeAll { $0.to + Self.spanSlack < start }
        }
        return true
    }
}
