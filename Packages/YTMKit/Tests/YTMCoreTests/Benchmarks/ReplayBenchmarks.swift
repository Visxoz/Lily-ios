import Foundation
import Testing
@testable import YTMCore

@Suite(.serialized) struct ReplayBenchmarks {
    @Test func historyPreviewAndImport() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let start = Date(timeIntervalSince1970: 1_609_459_200)
        let months = CoreBench.full ? 60 : 3
        let perMonth = CoreBench.full ? 300 : 12
        let regulars = perMonth / 3
        var history = ListeningHistory(source: .lastFM)
        for offset in (0..<months).reversed() {
            let month = try #require(calendar.date(byAdding: .month, value: offset, to: start))
            for i in (0..<(perMonth * 5)).reversed() {
                let slot = i % perMonth
                let id = slot < regulars ? slot : slot + offset * (perMonth - regulars)
                let at = month.addingTimeInterval(Double(i * 1_500))
                history.append(title: "Track \(id)", artist: "Artist \(id % 120)", album: "Album \(id % 300)", at: at)
            }
        }
        let stats = ReplayStats()
        let ranked = stats.importable(history, calendar: calendar)
        let plays = min(months, ReplayStats.monthLimit) * perMonth * 5
        #expect(ranked.plays.count == plays)
        let found = Dictionary(uniqueKeysWithValues: ranked.songs.prefix(ranked.searched).map { row in
            (row, Track(id: row.title, title: row.title, duration: 195))
        })
        let preview = CoreBench.run("replay_import_preview", samples: 15, unit: "history") {
            let result = stats.importable(history, calendar: calendar)
            return UInt64(result.plays.count + result.songs.count + result.searched)
        }
        let apply = CoreBench.run("replay_import_apply", samples: 15, unit: "history") {
            var copy = stats
            guard copy.add(ranked, songs: found, calendar: calendar) else { return 0 }
            return UInt64(copy.months.reduce(0) { $0 + $1.total.plays })
        }
        #expect(preview.digest > 0 && apply.digest > 0)
    }

    @Test func importBeyondTheMonthlySongLimit() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let date = Date(timeIntervalSince1970: 1_609_459_200)
        let limit = ReplayStats.songLimit
        let pool = BenchFixtures.tracks(count: limit + 1)
        var history = ListeningHistory(source: .lastFM)
        for track in pool {
            history.append(title: track.title, artist: "Artist", album: "", at: date)
        }
        var stats = ReplayStats()
        let key = ReplayMonth(date, calendar: calendar)
        let existing = Track(id: "existing", title: "Existing")
        let displaced = Track(id: "displaced", title: "Displaced")
        stats.add(existing.id, ReplayStats.Song(existing), .init(plays: 2, seconds: 360), in: key)
        stats.add(displaced.id, ReplayStats.Song(displaced), .init(plays: 1, seconds: 30), in: key)
        let ranked = stats.importable(history, calendar: calendar)
        try #require(ranked.searched == limit)
        let found = Dictionary(uniqueKeysWithValues: zip(ranked.songs.prefix(limit), pool))
        let preview = CoreBench.run("replay_import_preview_over_limit", unit: "history") {
            let result = stats.importable(history, calendar: calendar)
            return UInt64(result.searched + result.plays.count)
        }
        let apply = CoreBench.run("replay_import_apply_over_limit", unit: "history") {
            var copy = stats
            guard copy.add(ranked, songs: found, calendar: calendar), let month = copy.months.first else { return 0 }
            return UInt64(month.total.plays + month.songs.count)
        }
        #expect(preview.digest > 0 && apply.digest > 0)
        let added = stats.add(ranked, songs: found, calendar: calendar)
        #expect(added)
        let month = try #require(stats.months.first)
        #expect(month.total.plays == limit + 4)
        #expect(month.songs.count == limit)
        #expect(month.songs[existing.id]?.plays == 2)
        #expect(month.songs[displaced.id] == nil)
        #expect(stats.tracks[displaced.id] == nil)
    }

    @Test func releaseRadarAndReplayAtCapacity() {
        var stats = ReplayStats()
        let months = CoreBench.full ? ReplayStats.monthLimit : 3
        let songs = CoreBench.full ? ReplayStats.songLimit : 12
        let pool = BenchFixtures.tracks(count: months * songs)
        for (index, track) in pool.enumerated() {
            let offset = index / songs
            let key = ReplayMonth(year: 2024 + offset / 12, month: offset % 12 + 1)
            let plays = index % 10 + 1
            stats.add(track.id, ReplayStats.Song(track), .init(plays: plays, seconds: plays * 180), in: key)
        }
        // Check every ID and tie outside the timed loop, keeping the original benchmark comparable.
        let expected = pool.indices.sorted { a, b in
            a % 10 != b % 10 ? a % 10 > b % 10 : pool[a].id < pool[b].id
        }.prefix(300).map { pool[$0].id }
        #expect(stats.mostPlayed(top: 300).map(\.id) == expected)
        let radar = CoreBench.run("replay_release_radar_300", unit: "list") {
            let songs = stats.mostPlayed(top: 300)
            return UInt64(songs.count + (songs.first?.title.count ?? 0))
        }
        let summary = CoreBench.run("replay_full_alltime_top_10", unit: "summary") {
            let result = stats.summary(of: .allTime, top: 10)
            return UInt64(result.plays + result.songs.count + result.artists.count + result.albums.count)
        }
        #expect(radar.digest > 0 && summary.digest > 0)
    }
}
