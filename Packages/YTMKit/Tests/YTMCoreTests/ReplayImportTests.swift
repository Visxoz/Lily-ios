import Foundation
import Testing
@testable import YTMCore

struct ReplayImportTests {
    private let calendar = gmtCalendar

    private func moment(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)) ?? .distantPast
    }

    private func spotify(_ title: String?, ms: Int, ending ts: String) -> String {
        let name = title.map { "\"\($0)\"" } ?? "null"
        return #"{"ts": "\#(ts)", "ms_played": \#(ms), "master_metadata_track_name": \#(name), "master_metadata_album_artist_name": "Band", "master_metadata_album_album_name": "Record"}"#
    }

    private func history(_ entries: [String]) -> ListeningHistory {
        var history = ListeningHistory()
        _ = history.read(Data("[\(entries.joined(separator: ","))]".utf8))
        return history
    }

    @Test func readsSpotifysExtendedHistory() {
        let read = history([
            spotify("Song", ms: 200_000, ending: "2026-11-10T12:03:20Z"),
            spotify("Skipped", ms: 5000, ending: "2026-11-10T12:05:00Z"),
            spotify(nil, ms: 600_000, ending: "2026-11-10T13:00:00Z"),
        ])
        #expect(read.source == .spotify)
        #expect(read.songs.map(\.title) == ["Song"], "skips and podcasts left out")
        #expect(read.songs.first?.album == "Record")
        #expect(read.plays.first?.at == moment(2026, 11, 10), "Spotify times the end")
        #expect(read.plays.first?.seconds == 200)
    }

    @Test func readsSpotifysYearlyHistoryAndTakeout() {
        let entry = #"{"endTime": "2026-11-10 12:01", "artistName": "Band", "trackName": "Song", "msPlayed": 60000}"#
        let yearly = history([entry])
        #expect(yearly.plays.first?.at == moment(2026, 11, 10))
        var extended = history([spotify("Song", ms: 60000, ending: "2026-11-10T12:01:00Z")])
        let both = extended.read(Data("[\(entry)]".utf8))
        #expect(!both, "the yearly files repeat the extended history")

        var takeout = history([
            #"{"header": "YouTube Music", "title": "Watched Song", "titleUrl": "https://music.youtube.com/watch?v=abc", "subtitles": [{"name": "Band - Topic"}], "time": "2026-11-10T12:00:00.250Z"}"#,
            #"{"header": "YouTube", "title": "Watched Clip", "titleUrl": "https://www.youtube.com/watch?v=def", "time": "2026-11-10T12:00:00Z"}"#,
        ])
        #expect(takeout.source == .takeout)
        #expect(takeout.songs.map { "\($0.title) by \($0.artist)" } == ["Song by Band"], "YouTube's own videos left out")
        #expect(takeout.plays.first?.seconds == nil)
        let mixed = takeout.read(Data("[\(spotify("Song", ms: 60000, ending: "2026-11-10T12:00:00Z"))]".utf8))
        #expect(!mixed, "one source at a time")
    }

    @Test func takeoutsWordingIsCutInAnyLanguage() {
        let entries = ["Vous avez regardé Song", "Vous avez regardé Other"].map { title in
            #"{"header": "YouTube Music", "title": "\#(title)", "titleUrl": "https://music.youtube.com/watch?v=abc", "subtitles": [{"name": "Band"}], "time": "2026-11-10T12:00:00Z"}"#
        }
        #expect(history(entries).songs.map(\.title) == ["Song", "Other"])
        let german = ListeningHistory.wording(["Song angesehen", "Other angesehen"])
        #expect(german.prefix == 0 && german.suffix == 10)
        let alone = ListeningHistory.wording(["Watched Song"])
        #expect(alone.prefix == 8 && alone.suffix == 0, "one title alone can't show the wording")
        let shared = ListeningHistory.wording(["Watched Love Song", "Watched Love Story"])
        #expect(shared.prefix == 8 && shared.suffix == 0, "a first word every song shares stays")
    }

    @Test func takeoutsUnmatchedPlaysTakeTheFoundSongsAverage() {
        var stats = ReplayStats()
        let entries = ["A", "B"].map { title in
            #"{"header": "YouTube Music", "title": "Watched \#(title)", "titleUrl": "https://music.youtube.com/watch?v=abc", "subtitles": [{"name": "Band"}], "time": "2026-11-10T12:00:00.250Z"}"#
        }
        let read = history(entries)
        let a = read.songs.first { $0.title == "A" }
        let added = stats.add(read, songs: a.map { [$0: Track(id: "a", title: "A", duration: 240)] } ?? [:], calendar: calendar)
        #expect(added)
        #expect(stats.summary(of: .allTime, top: 5).minutes == 8, "the song not found counts as long as the one found")
    }

    @Test func importsOnceWithUnmatchedTimeKept() throws {
        var stats = ReplayStats()
        let read = history([
            spotify("A", ms: 200_000, ending: "2026-11-10T12:03:20Z"),
            spotify("A", ms: 200_000, ending: "2026-11-11T12:03:20Z"),
            spotify("B", ms: 100_000, ending: "2026-11-12T21:01:40Z"),
        ])
        let ranked = stats.importable(read, calendar: calendar)
        #expect(ranked.songs.map(\.title) == ["A", "B"], "most played first")
        let a = Track(id: "a", title: "A", artists: [ArtistRef(id: "UCb", name: "Band")])
        let added = stats.add(read, songs: [ranked.songs[0]: a], calendar: calendar)
        #expect(added)
        let summary = stats.summary(of: .allTime, top: 5)
        #expect(summary.songs.map(\.id) == ["a"])
        #expect(summary.plays == 3, "an unmatched song's play counts in the total")
        #expect(summary.minutes == 8)
        #expect(stats.minutesByDay(of: ReplayMonth(year: 2026, month: 11)) == [0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 3, 2])
        #expect(stats.minutesByHour(of: .allTime)[21] == 2)
        #expect(stats.since == nil, "imports aren't Lily's own plays")
        let days = try #require(ReplayDays(from: moment(2026, 11, 10), through: moment(2026, 11, 12), calendar: calendar))
        let range = stats.summary(of: .days(days), top: 5)
        #expect(!range.partial && range.plays == 3 && range.songs.map(\.id) == ["a"], "each day's songs kept")
        let again = stats.add(read, songs: [ranked.songs[0]: a], calendar: calendar)
        #expect(!again, "a file read again adds nothing")

        var scrobbles = ListeningHistory(source: .lastFM)
        scrobbles.append(title: "A", artist: "Band", album: "", at: moment(2026, 11, 11))
        scrobbles.append(title: "C", artist: "Band", album: "", at: moment(2026, 11, 20))
        #expect(stats.importable(scrobbles, calendar: calendar).plays.map(\.at) == [moment(2026, 11, 20)], "Spotify scrobbles to Last.fm")
    }

    @Test func lilysOwnPlaysAreLeftOutOfHistoriesHoldingThem() {
        var stats = ReplayStats()
        stats.add(.init(Track(id: "x", title: "X"), plays: 1, seconds: 60, at: moment(2026, 11, 20), calendar: calendar))
        let entries = ["2026-11-10T12:00:00Z", "2026-11-25T12:00:00Z"].map { time in
            #"{"header": "YouTube Music", "title": "Watched Song", "titleUrl": "https://music.youtube.com/watch?v=abc", "subtitles": [{"name": "Band"}], "time": "\#(time)"}"#
        }
        #expect(stats.importable(history(entries), calendar: calendar).plays.map(\.at) == [moment(2026, 11, 10)])
        let elsewhere = history([spotify("Song", ms: 60000, ending: "2026-11-25T12:01:00Z")])
        #expect(stats.importable(elsewhere, calendar: calendar).plays.count == 1, "Lily never plays into Spotify")
        #expect(stats.scrobbleWindow(now: moment(2026, 12, 1), calendar: calendar)?.end == moment(2026, 11, 20))
        var scrobbles = ListeningHistory(source: .lastFM)
        scrobbles.append(title: "A", artist: "Band", album: "", at: moment(2026, 11, 11))
        let added = stats.add(scrobbles, songs: [:], calendar: calendar)
        #expect(added)
        #expect(stats.scrobbleWindow(now: moment(2026, 12, 1), calendar: calendar)?.start == moment(2026, 11, 11), "scrobbles imported aren't asked for again")
    }

    @Test func aFilePickedLaterFillsTheGapBetweenOthers() {
        var stats = ReplayStats()
        let ends = ["2026-01-10T12:01:00Z", "2026-03-10T12:01:00Z"]
        let added = stats.add(history(ends.map { spotify("A", ms: 60000, ending: $0) }), songs: [:], calendar: calendar)
        #expect(added)
        let between = history([spotify("A", ms: 60000, ending: "2026-02-10T12:01:00Z")])
        #expect(stats.importable(between, calendar: calendar).plays.count == 1, "only runs of plays count as imported")
    }

    @Test func nonAdjacentMonthRunsKeepOrderAndRecheckCoverageAfterMatching() {
        var stats = ReplayStats()
        let first = spotify("January", ms: 60_000, ending: "2026-01-05T12:01:00Z")
        let middle = spotify("Covered", ms: 90_000, ending: "2026-01-12T12:01:30Z")
        let last = spotify("January", ms: 60_000, ending: "2026-01-16T12:01:00Z")
        let other = spotify("February", ms: 120_000, ending: "2026-02-02T12:02:00Z")
        let ranked = stats.importable(history([other, first, middle, last, other, last]), calendar: calendar)
        let found = Dictionary(uniqueKeysWithValues: ranked.songs.map { ($0, Track(id: $0.title, title: $0.title)) })
        let covered = stats.add(history([middle]), songs: [:], calendar: calendar)
        #expect(covered)
        let fresh = stats.importable(ranked, calendar: calendar)
        #expect(fresh.songs.map(\.title) == ["January", "February"])
        #expect(fresh.plays.map(\.song) == [1, 0, 0, 1, 0])
        #expect(fresh.plays.map(\.seconds) == [120, 60, 60, 120, 60])
        let added = stats.add(ranked, songs: found, calendar: calendar)
        #expect(added)
        #expect(stats.months.map(\.total.plays) == [2, 4])
        #expect(stats.months.map(\.total.seconds) == [240, 270])
        #expect(stats.tracks["Covered"] == nil)
        let again = stats.add(ranked, songs: found, calendar: calendar)
        #expect(!again)
    }

    @Test func aMonthlyTieAtTheSearchLimitKeepsSourceOrder() {
        let entries = (0...ReplayStats.songLimit).map { id in
            spotify("Track \(id)", ms: 60_000, ending: "2026-11-01T12:01:00Z")
        }
        let read = history(entries)
        let ranked = ReplayStats().importable(read, calendar: calendar)
        #expect(ranked.searched == ReplayStats.songLimit)
        #expect(ranked.songs == read.songs)
    }

    @Test func repeatedLocalHourAndTwoRowsMatchingOneSong() throws {
        var london = calendar
        london.timeZone = try #require(TimeZone(identifier: "Europe/London"))
        let read = history([
            spotify("A", ms: 60_000, ending: "2026-10-25T00:31:00Z"),
            spotify("Other name", ms: 120_000, ending: "2026-10-25T01:32:00Z"),
        ])
        let found = Dictionary(uniqueKeysWithValues: read.songs.map { ($0, Track(id: "same", title: $0.title)) })
        var stats = ReplayStats()
        let added = stats.add(read, songs: found, calendar: london)
        #expect(added)
        #expect(stats.minutesByHour(of: .allTime)[1] == 3)
        #expect(stats.months.first?.songs["same"] == ReplayStats.Tally(plays: 2, seconds: 180))
        #expect(stats.daily.first?.songs["same"] == ReplayStats.Tally(plays: 2, seconds: 180))
        #expect(stats.tracks["same"]?.title == "A")
    }

    @Test func playsOlderThanTheMonthsKeptAreLeftOut() {
        let ends = (0...ReplayStats.monthLimit).map { month in
            String(format: "%04d-%02d-10T12:01:00Z", 2023 + month / 12, month % 12 + 1)
        }
        let ranked = ReplayStats().importable(history(ends.map { spotify("A", ms: 60000, ending: $0) }), calendar: calendar)
        #expect(ranked.plays.count == ReplayStats.monthLimit)
        #expect(ranked.plays.allSatisfy { $0.at > moment(2023, 2, 1) }, "even a song played since")
    }

    @Test func spansOlderThanTheMonthsKeptGo() {
        var stats = ReplayStats()
        let ends = (0..<ReplayStats.monthLimit).map { month in
            String(format: "%04d-%02d-10T12:01:00Z", 2023 + month / 12, month % 12 + 1)
        }
        let full = stats.add(history(ends.map { spotify("A", ms: 60000, ending: $0) }), songs: [:], calendar: calendar)
        #expect(full && stats.imports.count == ReplayStats.monthLimit)
        let added = stats.add(history([spotify("A", ms: 60000, ending: "2026-01-10T12:01:00Z")]), songs: [:], calendar: calendar)
        #expect(added)
        #expect(stats.imports.count == ReplayStats.monthLimit, "the oldest month's span goes with it")
    }

    @Test func aFullMonthCombinesPreviousPlaysBeforeRankingAnImport() throws {
        var stats = ReplayStats()
        let key = ReplayMonth(year: 2026, month: 11)
        for i in 0..<ReplayStats.songLimit {
            let id = "S\(i)"
            let plays = i == 0 ? 1 : 3
            stats.add(id, ReplayStats.Song(Track(id: id, title: id)), .init(plays: plays, seconds: plays * 60), in: key)
        }
        let read = history(["New", "New", "S0", "S0", "S0"].map {
            spotify($0, ms: 60_000, ending: "2026-11-10T12:01:00Z")
        })
        let found = Dictionary(uniqueKeysWithValues: read.songs.map { ($0, Track(id: $0.title, title: $0.title)) })
        let added = stats.add(read, songs: found, calendar: calendar)
        #expect(added)
        let month = try #require(stats.months.first)
        #expect(month.songs["S0"] == ReplayStats.Tally(plays: 4, seconds: 240))
        #expect(month.songs["New"] == nil)
        #expect(month.songs.count == ReplayStats.songLimit)
        #expect(month.total.plays == ReplayStats.songLimit * 3 + 3)
        #expect(stats.daily.first?.songs["New"]?.plays == 2)
    }

    @Test func aFullMonthKeepsItsMostPlayed() {
        var stats = ReplayStats()
        var entries: [String] = []
        for id in 0...ReplayStats.songLimit {
            let plays = id == ReplayStats.songLimit ? 1 : 2
            entries += repeatElement(spotify("S\(id)", ms: 60000, ending: "2026-11-10T12:01:00Z"), count: plays)
        }
        let read = history(entries)
        let ranked = stats.importable(read, calendar: calendar)
        #expect(ranked.searched == ReplayStats.songLimit)
        #expect(ranked.songs.last?.title == "S\(ReplayStats.songLimit)", "the least played isn't searched")
        let found = Dictionary(uniqueKeysWithValues: ranked.songs.map { ($0, Track(id: $0.title, title: $0.title)) })
        let added = stats.add(read, songs: found, calendar: calendar)
        #expect(added)
        let month = stats.months.first?.songs ?? [:]
        #expect(month.count == ReplayStats.songLimit)
        #expect(month["S\(ReplayStats.songLimit)"] == nil, "the least played goes")
        #expect(stats.summary(of: .allTime, top: 1).plays == 2 * ReplayStats.songLimit + 1)
    }

    @Test func anOlderFileBeganWithItsOldestMonth() throws {
        let old = #"{"months": [{"key": {"year": 2026, "month": 11}, "songs": {}}, {"key": {"year": 2026, "month": 9}, "songs": {}}], "tracks": {}}"#
        let stats = try JSONDecoder().decode(ReplayStats.self, from: Data(old.utf8))
        let september = Calendar.autoupdatingCurrent.date(from: DateComponents(year: 2026, month: 9))
        #expect(stats.since == september)
        let imported = #"{"months": [{"key": {"year": 2026, "month": 9}, "songs": {}}], "tracks": {}, "imports": []}"#
        let fresh = try JSONDecoder().decode(ReplayStats.self, from: Data(imported.utf8))
        #expect(fresh.since == nil, "imported months aren't Lily's")
    }
}
