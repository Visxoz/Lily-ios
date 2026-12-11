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
        let spans = imports.filter { $0.source == source || $0.source == .lastFM || source == .lastFM }
        let cutoff = source.holdsLilyPlays ? since : nil
        let fresh = history.plays.compactMap { play -> (play: ListeningHistory.Play, month: ReplayMonth)? in
            guard cutoff.map({ play.at < $0 }) ?? true,
                  !spans.contains(where: { $0.from - Self.spanSlack <= play.at && play.at <= $0.to + Self.spanSlack })
            else { return nil }
            return (play, ReplayMonth(play.at, calendar: calendar))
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

            mutating func add(_ tally: Tally, track: Track?, parts: DateComponents, detailed: Bool) {
                if let track {
                    songs[track.id, default: (Song(track), Tally())].tally += tally
                } else {
                    unmatched += tally
                }
                if let day = parts.day {
                    ReplayStats.add(tally.seconds, day: day, to: &days)
                    if detailed { detail[day, default: HeardDay()].add(tally, id: track?.id) }
                }
                if let hour = parts.hour { ReplayStats.add(tally.seconds, hour: hour, to: &hours) }
            }
        }
        var heard: [ReplayMonth: Heard] = [:]
        // Takeout and Last.fm give no time, so a song not found takes the found ones' average
        let lengths = found.values.compactMap(\.duration)
        let average = lengths.isEmpty ? 0 : lengths.reduce(0, +) / lengths.count
        // Older plays can't land in the days kept by song, so none are gathered for them
        let recent = times.last.flatMap { calendar.date(byAdding: .day, value: -Self.dayLimit, to: $0) } ?? from
        for play in history.plays {
            let parts = calendar.dateComponents([.year, .month, .day, .hour], from: play.at)
            let track = found[history.songs[play.song]]
            let tally = Tally(plays: 1, seconds: play.seconds.map { Int($0.rounded()) } ?? track?.duration ?? average)
            heard[ReplayMonth(parts), default: Heard()].add(tally, track: track, parts: parts, detailed: play.at >= recent)
        }
        // Newest month first so the oldest go, least played first as a full month spares the song just added
        for (key, month) in heard.sorted(by: { $0.key > $1.key }) {
            for (id, song) in month.songs.sorted(by: { $0.value.tally < $1.value.tally }) { add(id, song.song, song.tally, in: key) }
            guard let index = monthIndex(key, making: true) else { continue }
            addTime(month.unmatched, days: month.days, hours: month.hours, at: index)
            // A month's days run on from its first, so the calendar is asked once
            guard !month.detail.isEmpty, let first = Self.dayNumber(year: key.year, month: key.month, day: 1, calendar: calendar) else { continue }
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
