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

    /// Most files are chronological, so one range usually covers a whole month
    private struct Batch {
        let month: ReplayMonth
        var indices: Range<Int>
    }

    /// Checked again after matching, as Lily may have played or imported more in the meantime
    private func batches(_ plays: [ListeningHistory.Play], source: HistorySource, calendar: Calendar) -> [Batch] {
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
        var fresh: [Batch] = []
        var keys = Set(months.map(\.key))
        for (index, play) in plays.enumerated() {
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
            if let last = fresh.last, last.month == month, last.indices.upperBound == index {
                fresh[fresh.count - 1].indices = last.indices.lowerBound..<(index + 1)
            } else {
                keys.insert(month)
                fresh.append(Batch(month: month, indices: index..<(index + 1)))
            }
        }
        // Only the newest months stay, as for Lily's own plays
        if keys.count > Self.monthLimit {
            let kept = Set(keys.sorted(by: >).prefix(Self.monthLimit))
            fresh.removeAll { !kept.contains($0.month) }
        }
        return fresh
    }

    /// The plays Replay would take, songs that could make a month's top first then most played
    public func importable(_ history: ListeningHistory, calendar: Calendar) -> ListeningHistory {
        guard let source = history.source else { return history }
        let taken = batches(history.plays, source: source, calendar: calendar)
        guard !taken.isEmpty else { return ListeningHistory(source: source) }
        var counts: [ReplayMonth: [Int: Int]] = [:]
        func count(_ batch: Batch, into songs: inout [Int: Int]) {
            for play in history.plays[batch.indices] { songs[play.song, default: 0] += 1 }
        }
        for batch in taken { count(batch, into: &counts[batch.month, default: [:]]) }
        var totals = Array(repeating: (plays: 0, top: false), count: history.songs.count)
        for songs in counts.values {
            let all = songs.count <= Self.songLimit
            for (song, plays) in songs {
                totals[song].plays += plays
                if all { totals[song].top = true }
            }
            if !all {
                let best = songs.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                for (song, _) in best.prefix(Self.songLimit) { totals[song].top = true }
            }
        }
        // Stable sorting leaves tied songs in the order they first appeared
        var ranked = totals.indices.filter { totals[$0].plays > 0 }
        ranked.sort { a, b in
            if totals[a].top != totals[b].top { return totals[a].top }
            return totals[a].plays > totals[b].plays
        }
        var places = Array(repeating: 0, count: history.songs.count)
        for (index, song) in ranked.enumerated() { places[song] = index }
        var plays: [ListeningHistory.Play] = []
        plays.reserveCapacity(taken.reduce(0) { $0 + $1.indices.count })
        for batch in taken {
            for play in history.plays[batch.indices] {
                plays.append(.init(song: places[play.song], at: play.at, seconds: play.seconds))
            }
        }
        return ListeningHistory(
            source: source, songs: ranked.map { history.songs[$0] }, plays: plays,
            searched: min(ranked.prefix(while: { totals[$0].top }).count, ImportRow.maxRows)
        )
    }

    /// Unmatched songs add plays and time to the month alone, false when nothing was new
    public mutating func add(_ history: ListeningHistory, songs found: [ImportRow: Track], calendar: Calendar) -> Bool {
        guard let source = history.source else { return false }
        let taken = batches(history.plays, source: source, calendar: calendar)
        guard !taken.isEmpty else { return false }
        var times: [Date] = []
        times.reserveCapacity(taken.reduce(0) { $0 + $1.indices.count })
        for batch in taken {
            for play in history.plays[batch.indices] { times.append(play.at) }
        }
        times.sort()
        guard var from = times.first else { return false }
        struct HeardDay {
            var total = Tally()
            var songs: [String: Tally] = [:]

            mutating func add(_ tally: Tally, id: String?) {
                total += tally
                if let id { songs[id, default: Tally()] += tally }
            }
        }
        // Keep a position in the immutable matches, so each month needn't copy the whole song
        typealias Position = Dictionary<ImportRow, Track>.Index
        typealias MatchedSongs = [String: (position: Position, tally: Tally)]
        struct Match {
            let id: String
            let duration: Int?
            let position: Position
        }
        struct Heard {
            var songs: MatchedSongs = [:]
            var unmatched = Tally()
            var days: [Int] = []
            var hours: [Int] = []
            /// By day of the month, recent days only
            var detail: [Int: HeardDay] = [:]

            mutating func add(_ tally: Tally, track: Match?, day: Int?, hour: Int?, detailed: Bool) {
                if let track {
                    songs[track.id, default: (track.position, Tally())].tally += tally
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
        let foundByIndex = history.songs.map { row -> Match? in
            guard let index = found.index(forKey: row) else { return nil }
            let track = found.values[index]
            return Match(id: track.id, duration: track.duration, position: index)
        }
        func song(at index: Position) -> Song { Song(found.values[index]) }
        // Older plays can't land in the days kept by song, so none are gathered for them
        let recent = times.last.flatMap { calendar.date(byAdding: .day, value: -Self.dayLimit, to: $0) } ?? from
        var cachedDay: (start: Date, end: Date, standard: Bool, day: Int)?
        func tally(_ play: ListeningHistory.Play, into month: inout Heard) {
            let day: Int?
            let hour: Int?
            if let cached = cachedDay, play.at >= cached.start, play.at < cached.end {
                day = cached.day
                hour = cached.standard ? Int(play.at.timeIntervalSince(cached.start)) / 3600 : calendar.component(.hour, from: play.at)
            } else {
                let parts = calendar.dateComponents([.day, .hour], from: play.at)
                day = parts.day
                hour = parts.hour
                if let day, let interval = calendar.dateInterval(of: .day, for: play.at) {
                    cachedDay = (interval.start, interval.end, interval.duration == 86_400, day)
                }
            }
            let track = foundByIndex[play.song]
            let tally = Tally(plays: 1, seconds: play.seconds.map { Int($0.rounded()) } ?? track?.duration ?? average)
            month.add(tally, track: track, day: day, hour: hour, detailed: play.at >= recent)
        }
        func collect(_ batch: Batch, into month: inout Heard) {
            for play in history.plays[batch.indices] { tally(play, into: &month) }
        }
        for batch in taken { collect(batch, into: &heard[batch.month, default: Heard()]) }
        let epoch = Self.DayEpoch(calendar)
        // Newest month first so the oldest go, least played first as a full month spares the song just added
        for (key, var month) in heard.sorted(by: { $0.key > $1.key }) {
            let existing = monthIndex(key, making: false)
            let existingCount = existing.map { months[$0].songs.count } ?? 0
            if month.songs.count + existingCount <= Self.songLimit {
                for (id, entry) in month.songs { add(id, song(at: entry.position), entry.tally, in: key) }
            } else if month.songs.count > Self.songLimit {
                let ranked = month.songs.sorted { $0.value.tally > $1.value.tally }
                var kept: [MatchedSongs.Element] = []
                kept.reserveCapacity(Self.songLimit)
                var newKept = 0
                for entry in ranked {
                    if let existing, months[existing].songs[entry.key] != nil {
                        kept.append(entry)
                    } else if newKept < Self.songLimit {
                        kept.append(entry)
                        newKept += 1
                    } else {
                        month.unmatched += entry.value.tally
                    }
                }
                for (id, entry) in kept.reversed() { add(id, song(at: entry.position), entry.tally, in: key) }
            } else {
                for (id, entry) in month.songs.sorted(by: { $0.value.tally < $1.value.tally }) {
                    add(id, song(at: entry.position), entry.tally, in: key)
                }
            }
            guard let index = monthIndex(key, making: true) else { continue }
            addTime(month.unmatched, days: month.days, hours: month.hours, at: index)
            // A month's days run on from its first, so the calendar is asked once
            guard !month.detail.isEmpty, let first = epoch.dayNumber(year: key.year, month: key.month, day: 1) else { continue }
            for (day, detail) in month.detail {
                addDay(detail.total, songs: detail.songs, on: first + day - 1) { month.songs[$0].map { song(at: $0.position) } }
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
