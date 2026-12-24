import Foundation
import Testing
@testable import YTMCore

struct ReplayStatsTests {
    private let calendar = gmtCalendar

    private func day(_ year: Int, _ month: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: 15)) ?? .distantPast
    }

    private func song(_ id: String, by artists: [ArtistRef] = [], album: String? = nil) -> Track {
        Track(id: id, title: "Song \(id)", artists: artists, album: album.map { AlbumRef(id: $0, name: "Album \($0)") }, thumbnail: "https://i.ytimg.com/\(id).jpg")
    }

    private func play(_ track: Track, _ stats: inout ReplayStats, times: Int = 1, seconds: Double = 0, in date: Date) {
        for _ in 0..<times { stats.add(.init(track, plays: 1, seconds: seconds, at: date, calendar: calendar)) }
    }

    @Test func ranksByPlaysThenTime() {
        var stats = ReplayStats()
        let now = day(2026, 11)
        play(song("a"), &stats, times: 3, seconds: 60, in: now)
        play(song("b"), &stats, times: 3, seconds: 100, in: now)
        play(song("c"), &stats, seconds: 600, in: now)
        let summary = stats.summary(of: .allTime, top: 2)
        #expect(summary.songs.map(\.id) == ["b", "a"], "ties go to the longer heard, limited to two")
        #expect(summary.plays == 7)
        #expect(summary.minutes == (180 + 300 + 600) / 60)
    }

    @Test func mostPlayedRanksByPlaysAndIDAndFillsGapsInOldFiles() throws {
        let json = #"{"months":[{"key":{"year":2026,"month":11},"songs":{"missing":{"plays":99,"seconds":60},"a":{"plays":2,"seconds":1},"b":{"plays":2,"seconds":600},"c":{"plays":1,"seconds":60}}}],"tracks":{"a":{"title":"Last"},"b":{"title":"First"},"c":{"title":"Other"}}}"#
        var stats = try JSONDecoder().decode(ReplayStats.self, from: Data(json.utf8))
        play(song("c"), &stats, times: 2, in: day(2026, 12))
        #expect(stats.mostPlayed(top: 0).isEmpty)
        #expect(stats.mostPlayed(top: 2).map(\.id) == ["c", "a"])
        #expect(stats.mostPlayed(top: .max).map(\.id) == ["c", "a", "b"])
    }

    @Test func timeOnlyJoinsAPlayAlreadyCounted() {
        var stats = ReplayStats()
        let early = stats.add(.init(song("a"), plays: 0, seconds: 30, at: day(2026, 11), calendar: calendar))
        #expect(!early && stats.isEmpty)
        play(song("a"), &stats, seconds: 20, in: day(2026, 11))
        #expect(stats.summary(of: .allTime, top: 5).minutes == 1, "never none once anything was heard")
        let more = stats.add(.init(song("a"), plays: 0, seconds: 70, at: day(2026, 11), calendar: calendar))
        let tiny = stats.add(.init(song("a"), plays: 0, seconds: 0.2, at: day(2026, 11), calendar: calendar))
        #expect(more)
        #expect(!tiny, "nothing to add")
        #expect(stats.summary(of: .allTime, top: 5).minutes == 2, "90 s to the nearest minute")
        #expect(stats.summary(of: .allTime, top: 5).plays == 1)
    }

    @Test func periodsGoByTheCalendarMonthAndYear() {
        var stats = ReplayStats()
        let november = ReplayMonth(year: 2026, month: 11)
        play(song("a"), &stats, in: day(2026, 11))
        play(song("b"), &stats, in: day(2026, 10))
        play(song("c"), &stats, in: day(2025, 12))
        #expect(stats.summary(of: .month(november), top: 5).songs.map(\.id) == ["a"])
        #expect(Set(stats.summary(of: .year(2026), top: 5).songs.map(\.id)) == ["a", "b"])
        #expect(stats.summary(of: .allTime, top: 5).plays == 3)
        #expect(stats.periods(now: day(2026, 11), calendar: calendar) == [
            .month(november), .year(2026), .allTime,
            .month(ReplayMonth(year: 2026, month: 10)), .month(ReplayMonth(year: 2025, month: 12)), .year(2025),
        ])
        #expect(stats.periods(now: day(2027, 1), calendar: calendar).prefix(3) == [.month(ReplayMonth(year: 2027, month: 1)), .year(2027), .allTime], "an empty month still leads")
    }

    @Test func artistsAndAlbumsComeFromTheSongs() {
        var stats = ReplayStats()
        let now = day(2026, 11)
        let x = ArtistRef(id: "UCx", name: "X")
        play(song("a", by: [x], album: "A"), &stats, times: 2, in: now)
        play(song("b", by: [ArtistRef(id: nil, name: "x")], album: "A"), &stats, in: now)
        play(song("c", by: [ArtistRef(id: "UCy", name: "Y")]), &stats, times: 2, in: now)
        play(song("d", by: [ArtistRef(id: nil, name: "Nobody")]), &stats, times: 5, in: now)
        let summary = stats.summary(of: .allTime, top: 5)
        #expect(summary.songs.first?.id == "d", "d's, played the most")
        #expect(summary.artists.map(\.id) == ["UCx", "UCy"], "by name, those with no ID anywhere left out as they open no page")
        #expect(summary.artists.first?.subtitle == "3 plays")
        #expect(summary.albums.map(\.id) == ["A"])
        #expect(summary.albums.first?.thumbnail != nil)
    }

    @Test func caseOnlyDuplicateArtistsCountOnceAndTitleTiesGoByID() {
        var stats = ReplayStats()
        let now = day(2026, 11)
        let artists = [ArtistRef(id: nil, name: "x"), ArtistRef(id: "UCx", name: "X")]
        play(Track(id: "b", title: "Twin", artists: artists), &stats, times: 2, in: now)
        play(Track(id: "a", title: "Twin", artists: artists), &stats, times: 2, in: now)
        let summary = stats.summary(of: .allTime, top: 5)
        #expect(summary.songs.map(\.id) == ["a", "b"], "same title and tally, so by ID as the story ranks them")
        #expect(summary.artists.map(\.id) == ["UCx"], "the duplicate lends its channel ID")
        #expect(summary.artists.first?.subtitle == "4 plays", "counted once a song, not once a credit")
    }

    @Test func keepsThirtySixMonthsAndEachMonthsMostPlayed() {
        var stats = ReplayStats()
        for month in 0...ReplayStats.monthLimit {
            play(song("m\(month)"), &stats, in: day(2020 + month / 12, month % 12 + 1))
        }
        #expect(stats.months.count == ReplayStats.monthLimit)
        #expect(stats.tracks["m0"] == nil, "the oldest month's songs go with it")
        #expect(stats.tracks["m\(ReplayStats.monthLimit)"] != nil)

        var full = ReplayStats()
        let now = day(2026, 11)
        for id in 0..<ReplayStats.songLimit {
            play(song("s\(id)"), &full, times: 2, seconds: Double(id + 1), in: now)
        }
        play(song("new"), &full, in: now)
        let month = full.months.first?.songs ?? [:]
        #expect(month.count == ReplayStats.songLimit)
        #expect(month["new"] != nil, "the song just played is spared")
        #expect(month["s0"] == nil, "the least played goes")
        #expect(full.tracks["s0"] != nil, "its record stays while a kept day still holds it")
        let summary = full.summary(of: .allTime, top: 5)
        #expect(summary.plays == 2 * ReplayStats.songLimit + 1, "a dropped song's plays stay in the month's total")
        #expect(summary.minutes == ReplayStats.songLimit * (ReplayStats.songLimit + 1) / 60)
        full.add(.init(song("s0"), plays: 0, seconds: 60, at: now, calendar: calendar))
        #expect(full.summary(of: .allTime, top: 5).minutes == summary.minutes + 1, "and so does its time")
    }

    @Test func aFileMissingFieldsStillReads() throws {
        let json = #"{"months": [{"key": {"year": 2026, "month": 11}, "songs": {"a": {"plays": 2, "seconds": 120}, "b": {"plays": 1, "seconds": 60}}}], "tracks": {"a": {"title": "Song a"}}}"#
        let stats = try JSONDecoder().decode(ReplayStats.self, from: Data(json.utf8))
        let summary = stats.summary(of: .allTime, top: 5)
        #expect(summary.plays == 3, "a month without its total sums its songs")
        #expect(summary.minutes == 3)
        #expect(summary.songs == [Track(id: "a", title: "Song a")], "a song kept by its title alone, one with none left out")
    }

    @Test func aSongKeepsWhatItsRowNeeds() throws {
        let video = Track(
            id: "v", title: "Video", artists: [ArtistRef(id: "UCx", name: "X")], album: AlbumRef(id: "A", name: "Album A"),
            duration: 213, thumbnail: "https://i.ytimg.com/v.jpg", isVideo: true, isUpload: true
        )
        var stats = ReplayStats()
        play(video, &stats, in: day(2026, 11))
        play(song("b"), &stats, in: day(2026, 11))
        let data = try JSONEncoder().encode(stats)
        let saved = try JSONDecoder().decode(ReplayStats.self, from: data)
        #expect(saved.summary(of: .allTime, top: 5).songs.first(where: { $0.id == "v" }) == video)
        #expect(!String(decoding: data, as: UTF8.self).contains("false"), "flags saved only when true")
    }

    private func moment(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)) ?? .distantPast
    }

    @Test func keepsTimeByDayAndHour() throws {
        var stats = ReplayStats()
        play(song("a"), &stats, seconds: 600, in: moment(2026, 11, 3, 21))
        stats.add(.init(song("a"), plays: 0, seconds: 60, at: moment(2026, 11, 3, 21), calendar: calendar))
        play(song("b"), &stats, seconds: 120, in: moment(2026, 11, 1, 0))
        play(song("c"), &stats, seconds: 6000, in: moment(2026, 10, 3, 21))
        #expect(stats.minutesByDay(of: ReplayMonth(year: 2026, month: 11)) == [2, 0, 11])
        var hours = Array(repeating: 0, count: 24)
        hours[0] = 2
        hours[21] = 11
        #expect(stats.minutesByHour(of: .month(ReplayMonth(year: 2026, month: 11))) == hours)
        hours[21] = 111
        #expect(stats.minutesByHour(of: .allTime) == hours)
        let saved = try JSONDecoder().decode(ReplayStats.self, from: JSONEncoder().encode(stats))
        #expect(saved.minutesByDay(of: ReplayMonth(year: 2026, month: 11)) == [2, 0, 11], "saved and read back")
    }

    @Test func aFileFromBeforeDaysWereKeptHasNone() throws {
        let json = #"{"months": [{"key": {"year": 2026, "month": 11}, "songs": {"a": {"plays": 1, "seconds": 600}}}], "tracks": {"a": {"title": "Song a"}}}"#
        let stats = try JSONDecoder().decode(ReplayStats.self, from: Data(json.utf8))
        #expect(stats.minutesByDay(of: ReplayMonth(year: 2026, month: 11)).isEmpty)
        #expect(stats.minutesByHour(of: .allTime) == Array(repeating: 0, count: 24))
        #expect(stats.milestones(now: moment(2026, 11, 3), calendar: calendar, top: 5).streak == 0)
    }

    @Test func streaksRunAcrossMonthsAndYears() {
        var stats = ReplayStats()
        for day in [moment(2025, 12, 30), moment(2025, 12, 31), moment(2026, 1, 1), moment(2026, 1, 5), moment(2026, 1, 6)] {
            play(song("a"), &stats, seconds: 60, in: day)
        }
        let yesterday = stats.milestones(now: moment(2026, 1, 7, 8), calendar: calendar, top: 5)
        #expect(yesterday.streak == 2, "unbroken until today's first play")
        #expect(yesterday.longestStreak == 3, "over the new year")
        #expect(stats.milestones(now: moment(2026, 1, 8), calendar: calendar, top: 5).streak == 0)
    }

    @Test func milestonesTakeTheStepsReached() {
        var stats = ReplayStats()
        let x = ArtistRef(id: "UCx", name: "X")
        play(song("a", by: [x]), &stats, times: 30, seconds: 1200, in: day(2026, 11))
        play(song("a", by: [x]), &stats, times: 30, seconds: 1200, in: day(2026, 10))
        play(song("b", by: [ArtistRef(id: "UCy", name: "Y")]), &stats, times: 9, in: day(2025, 3))
        let milestones = stats.milestones(now: day(2026, 11), calendar: calendar, top: 5)
        #expect(milestones.songs.map(\.track.id) == ["a"], "nine plays reach no step")
        #expect(milestones.songs.first?.plays == 50, "60 plays over two months")
        #expect(milestones.hours == 10, "twenty hours")
        #expect(milestones.topArtists.map(\.year) == [2026, 2025])
        #expect(milestones.topArtists.first?.artist.id == "UCx")
    }

    @Test func playsBeforeTheFileWasReadJoinIt() {
        var saved = ReplayStats()
        play(song("a"), &saved, times: 2, in: day(2026, 11))
        var early = ReplayStats()
        play(song("a"), &early, in: day(2026, 11))
        play(song("b"), &early, in: day(2026, 11))
        saved.merge(early)
        let summary = saved.summary(of: .allTime, top: 5)
        #expect(summary.songs.map(\.id) == ["a", "b"])
        #expect(summary.plays == 4)
    }

    @Test func playsBeforeTheFileWasReadKeepTheirDayAndHour() {
        let november = ReplayMonth(year: 2026, month: 11)
        var saved = ReplayStats()
        play(song("a"), &saved, seconds: 120, in: moment(2026, 11, 2, 9))
        var early = ReplayStats()
        play(song("b"), &early, seconds: 60, in: moment(2026, 11, 2, 9))
        play(song("c"), &early, seconds: 180, in: moment(2026, 12, 1, 23))
        saved.merge(early)
        #expect(saved.minutesByDay(of: november) == [0, 3])
        #expect(saved.minutesByHour(of: .month(november))[9] == 3)
        #expect(saved.minutesByDay(of: ReplayMonth(year: 2026, month: 12)) == [3], "a month the file lacked")
    }

    @Test func weekdaysFollowTheCalendarsFirstDay() throws {
        var stats = ReplayStats()
        // Sunday, Monday and Tuesday, over a week's end and a month's
        play(song("a"), &stats, seconds: 120, in: moment(2026, 11, 29))
        play(song("a"), &stats, seconds: 180, in: moment(2026, 11, 30))
        play(song("a"), &stats, seconds: 240, in: moment(2026, 12, 1))
        var sunday = calendar
        sunday.firstWeekday = 1
        var monday = calendar
        monday.firstWeekday = 2
        #expect(stats.minutesByWeekday(of: .allTime, calendar: sunday) == [2, 3, 4, 0, 0, 0, 0])
        #expect(stats.minutesByWeekday(of: .allTime, calendar: monday) == [3, 4, 0, 0, 0, 0, 2])
        #expect(stats.minutesByWeekday(of: .month(ReplayMonth(year: 2026, month: 11)), calendar: monday) == [3, 0, 0, 0, 0, 0, 2])
        let range = try #require(ReplayDays(from: moment(2026, 11, 30), through: moment(2026, 12, 1), calendar: monday))
        #expect(stats.minutesByWeekday(of: .days(range), calendar: monday) == [3, 4, 0, 0, 0, 0, 0], "only the range's days")
    }

    @Test func topArtistRunBreaksOnAGap() {
        var stats = ReplayStats()
        let x = ArtistRef(id: "UCx", name: "X")
        let y = ArtistRef(id: "UCy", name: "Y")
        play(song("a", by: [x]), &stats, in: day(2026, 1))
        play(song("a", by: [x]), &stats, in: day(2026, 2))
        // March has no plays, so April starts afresh
        play(song("a", by: [x]), &stats, in: day(2026, 4))
        // Another channel ID under the same name is the same artist
        play(song("c", by: [ArtistRef(id: "UCx2", name: "x")]), &stats, in: day(2026, 5))
        let run = stats.topArtistRun(now: day(2026, 5), calendar: calendar)
        #expect(run?.name == "x", "named as in the newest month")
        #expect(run?.months == 2, "not four across the gap")
        #expect(stats.topArtistRun(now: day(2026, 6), calendar: calendar)?.months == 2, "still running in the month after")
        #expect(stats.topArtistRun(now: day(2026, 7), calendar: calendar) == nil, "nothing heard last month")
        play(song("b", by: [y]), &stats, times: 2, in: day(2026, 6))
        #expect(stats.topArtistRun(now: day(2026, 6), calendar: calendar) == nil, "a run must reach the newest month")

        // Elul 5786 then Tishri 5787, months in a row though their numbers aren't
        var hebrew = Calendar(identifier: .hebrew)
        hebrew.timeZone = .gmt
        var lunar = ReplayStats()
        for date in [moment(2026, 9, 1), moment(2026, 9, 20)] {
            lunar.add(.init(song("a", by: [x]), plays: 1, seconds: 0, at: date, calendar: hebrew))
        }
        #expect(lunar.months.count == 2, "the dates fall in two Hebrew months")
        #expect(lunar.topArtistRun(now: moment(2026, 9, 25), calendar: hebrew)?.months == 2, "months in a row by the calendar")
    }

    @Test func changeNeedsAWholeEarlierPeriod() throws {
        let november = ReplayPeriod.month(ReplayMonth(year: 2026, month: 11))
        var stats = ReplayStats()
        play(song("a"), &stats, seconds: 1800, in: moment(2026, 10, 10))
        play(song("a"), &stats, seconds: 2700, in: moment(2026, 11, 10))
        #expect(stats.change(of: november, now: moment(2026, 12, 15), calendar: calendar) == nil, "plays began after the 30 days before")
        play(song("a"), &stats, seconds: 60, in: moment(2026, 9, 20))
        let change = stats.change(of: november, now: moment(2026, 12, 15), calendar: calendar)
        #expect(change?.change == 0.5)
        #expect(change?.days == 30)
        #expect(stats.change(of: november, now: moment(2026, 11, 20), calendar: calendar) == nil, "the 19 days before hold nothing")
        #expect(stats.change(of: .allTime, now: moment(2026, 12, 15), calendar: calendar) == nil)

        // Years of Takeout long before Lily's first play on 20 October
        var hole = ReplayStats()
        hole.imports.append(ReplayStats.Imported(source: .takeout, from: moment(2019, 1, 1), to: moment(2024, 12, 31)))
        play(song("a"), &hole, seconds: 1800, in: moment(2026, 10, 20))
        play(song("a"), &hole, seconds: 2700, in: moment(2026, 11, 10))
        #expect(hole.change(of: november, now: moment(2026, 12, 15), calendar: calendar) == nil, "only 20 to 31 October was recorded")

        var week = ReplayStats()
        play(song("a"), &week, seconds: 60, in: moment(2026, 10, 1))
        play(song("a"), &week, seconds: 1740, in: moment(2026, 10, 30))
        play(song("a"), &week, seconds: 600, in: moment(2026, 11, 3))
        #expect(week.change(of: november, now: moment(2026, 11, 8), calendar: calendar) == nil, "29 minutes the week before")
        week.add(.init(song("a"), plays: 0, seconds: 60, at: moment(2026, 10, 30), calendar: calendar))
        #expect(week.change(of: november, now: moment(2026, 11, 7), calendar: calendar) == nil, "under a week")
        #expect(week.change(of: november, now: moment(2026, 11, 8), calendar: calendar)?.days == 7)
        // As in the month days began to be kept
        let october = try #require(week.months.firstIndex { $0.key == ReplayMonth(year: 2026, month: 10) })
        week.addTime(ReplayStats.Tally(seconds: 60), days: [], hours: [], at: october)
        #expect(week.change(of: november, now: moment(2026, 11, 8), calendar: calendar) == nil, "time in no day")
    }

    @Test func artistPortraitsPersistNormaliseAndFeedSummaryAndStory() throws {
        var stats = ReplayStats()
        let now = moment(2026, 11, 15, 12)
        // Dual channel IDs resolve deterministically to the strongest song's channel in both summary and story
        let main = ArtistRef(id: "UCmain", name: "Aurora")
        let alias = ArtistRef(id: "UCalias", name: "aurora")
        play(song("a", by: [main]), &stats, times: 5, seconds: 180, in: now)
        play(song("b", by: [alias]), &stats, times: 1, seconds: 180, in: now)

        let stored = stats.storeArtistThumbnails([
            "UCmain": "https://lh3.googleusercontent.com/portrait=w1440-h600-p-l90-rj",
            "UCbadHost": "https://evil.example/portrait.jpg",
            "../escape": "https://lh3.googleusercontent.com/escape=w240-h240",
        ])
        #expect(stored)
        let unchanged = stats.storeArtistThumbnails(["UCmain": "https://lh3.googleusercontent.com/portrait=w1440-h600-p-l90-rj"])
        #expect(!unchanged, "unchanged portrait is a no-op")
        let expected = "https://lh3.googleusercontent.com/portrait=w240-h240-p-l80-rj"
        #expect(stats.artistThumbnail(for: "UCmain") == expected)
        #expect(stats.artistThumbnail(for: "UCbadHost") == nil, "disallowed hosts are refused")
        #expect(stats.artistThumbnail(for: "../escape") == nil, "non-YouTube IDs are refused")

        let data = try JSONEncoder().encode(stats)
        let decoded = try JSONDecoder().decode(ReplayStats.self, from: data)
        let summary = decoded.summary(of: .allTime, top: 5)
        #expect(summary.artists.first?.id == "UCmain")
        #expect(summary.artists.first?.thumbnail == expected)
        let story = try #require(decoded.yearStory(for: 2026, now: now, calendar: calendar))
        #expect(story.topArtists.first?.channelId == "UCmain")
        #expect(story.topArtists.first?.thumbnail == expected)
        let milestones = decoded.milestones(now: now, calendar: calendar, top: 5)
        #expect(milestones.topArtists.first?.artist.thumbnail == expected)

        // Applying portraits patches both summary and story without rebuilding them
        var fresh = ReplayStats()
        play(song("a", by: [main]), &fresh, times: 5, seconds: 180, in: now)
        play(song("b", by: [alias]), &fresh, times: 1, seconds: 180, in: now)
        let before = fresh.summary(of: .allTime, top: 5)
        #expect(before.artists.first?.thumbnail == nil)
        #expect(before.applyingArtistThumbnails { _ in nil } == nil)
        let patched = try #require(before.applyingArtistThumbnails { $0 == "UCmain" ? expected : nil })
        #expect(patched.artists.first?.thumbnail == expected)
        let storyBefore = try #require(fresh.yearStory(for: 2026, now: now, calendar: calendar))
        #expect(storyBefore.topArtists.first?.thumbnail != expected)
        let storyPatched = try #require(storyBefore.applyingArtistThumbnails { $0 == "UCmain" ? expected : nil })
        #expect(storyPatched.topArtists.first?.thumbnail == expected)

        // Merge preserves artist portraits and decoding sanitises untrusted backups
        fresh.merge(stats)
        #expect(fresh.artistThumbnail(for: "UCmain") == expected)
        let dirty = #"{"months":[],"tracks":{},"artistThumbnails":{"UCok":"https://lh3.googleusercontent.com/ok=w1440-h600","UCbad":"https://evil.example/x.jpg","../bad":"https://lh3.googleusercontent.com/a=w240-h240"}}"#
        let cleaned = try JSONDecoder().decode(ReplayStats.self, from: Data(dirty.utf8))
        #expect(cleaned.artistThumbnails == ["UCok": "https://lh3.googleusercontent.com/ok=w240-h240-p-l80-rj"])
    }

    @Test func artistPortraitCacheRespectsItsCapAndKeepsTopArtists() {
        var stats = ReplayStats()
        let now = day(2026, 11)
        // Alphabetically earliest ID with high plays must survive ahead of low-play and unreferenced artists
        play(song("top", by: [ArtistRef(id: "UC000top", name: "Top")]), &stats, times: 20, in: now)
        var bulk: [String: String] = ["UC000top": "https://lh3.googleusercontent.com/top=w240-h240-p-l90-rj"]
        for i in 0..<ReplayStats.artistThumbnailLimit {
            let id = "UCref\(i)"
            if i < 499 {
                play(song("s\(i)", by: [ArtistRef(id: id, name: "R\(i)")]), &stats, times: 1, in: now)
            }
            bulk[id] = "https://lh3.googleusercontent.com/r\(i)=w240-h240-p-l90-rj"
        }
        let saved = stats.storeArtistThumbnails(bulk)
        #expect(saved)
        #expect(stats.artistThumbnails.count == ReplayStats.artistThumbnailLimit)
        #expect(stats.artistThumbnail(for: "UC000top") != nil)
        #expect(stats.artistThumbnail(for: "UCref499") == nil, "unreferenced artist evicted before referenced ones")

        // An unreferenced insert at a full cap of referenced artists is a net no-op
        let noop = stats.storeArtistThumbnails(["UCunref": "https://lh3.googleusercontent.com/u=w240-h240-p-l90-rj"])
        #expect(!noop)
        #expect(stats.artistThumbnail(for: "UCunref") == nil)
    }
}
