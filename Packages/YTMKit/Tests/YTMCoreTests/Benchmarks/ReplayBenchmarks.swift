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
