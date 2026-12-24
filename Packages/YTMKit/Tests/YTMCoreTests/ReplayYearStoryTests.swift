import Foundation
import Testing
@testable import YTMCore

struct ReplayYearStoryTests {
    private let calendar = gmtCalendar

    private func moment(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)) ?? .distantPast
    }

    private func track(
        _ id: String,
        title: String? = nil,
        artists: [ArtistRef] = [],
        album: AlbumRef? = nil,
        thumbnail: String? = nil
    ) -> Track {
        Track(
            id: id,
            title: title ?? "Song \(id)",
            artists: artists,
            album: album,
            thumbnail: thumbnail
        )
    }

    private func play(
        _ song: Track,
        in stats: inout ReplayStats,
        times: Int = 1,
        seconds: Double = 180,
        at date: Date,
        calendar overrideCalendar: Calendar? = nil
    ) {
        let cal = overrideCalendar ?? calendar
        for _ in 0..<times {
            stats.add(.init(song, plays: 1, seconds: seconds, at: date, calendar: cal))
        }
    }

    @Test func emptyYearReturnsNil() {
        var stats = ReplayStats()
        #expect(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar) == nil)
        play(track("other"), in: &stats, times: 3, seconds: 200, at: moment(2025, 6, 10))
        #expect(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar) == nil)
    }

    @Test func fullActiveYearBuildsAllTwelveSlidesAndInsights() throws {
        var stats = ReplayStats()
        let artistA = ArtistRef(id: "UCa", name: "Aurora")
        let artistB = ArtistRef(id: "UCb", name: "Boreal")
        let artistC = ArtistRef(id: nil, name: "Cobalt")
        let artistD = ArtistRef(id: "UCd", name: "Dusk")
        let artistE = ArtistRef(id: "UCe", name: "Echo")

        let albumA = AlbumRef(id: "albA", name: "Northern")
        let albumB = AlbumRef(id: "albB", name: "Solstice")
        let albumC = AlbumRef(id: "albC", name: "Tides")

        // Boreal's top song has no art so artist fallback must pick their next highest song with art
        let aArt1 = track("a1", title: "Prism", artists: [artistA], album: albumA, thumbnail: "https://lh3.googleusercontent.com/artA1=w120-h120-l80-rj")
        let aArt2 = track("a2", title: "Drift", artists: [artistA], album: albumA, thumbnail: "https://lh3.googleusercontent.com/artA2=w120-h120-l80-rj")
        let aArt3 = track("a3", title: "Glass", artists: [artistA], album: albumA, thumbnail: "https://lh3.googleusercontent.com/artA3=w120-h120-l80-rj")
        let bNoArt = track("b0", title: "Mist", artists: [artistB], album: albumB, thumbnail: nil)
        let b1 = track("b1", title: "Frost", artists: [artistB], album: albumB, thumbnail: "https://lh3.googleusercontent.com/artB1=w120-h120-l80-rj")
        let c1 = track("c1", title: "Harbour", artists: [artistC], album: albumC, thumbnail: "https://lh3.googleusercontent.com/artC1=w120-h120-l80-rj")
        let d1 = track("d1", title: "Lantern", artists: [artistD], album: nil, thumbnail: "https://lh3.googleusercontent.com/artD1=w120-h120-l80-rj")
        let e1 = track("e1", title: "Signal", artists: [artistE], album: nil, thumbnail: "https://lh3.googleusercontent.com/artE1=w120-h120-l80-rj")

        // Prior year baseline so yearOverYear comparison succeeds
        play(aArt1, in: &stats, times: 1, seconds: 60, at: moment(2024, 12, 20, 22))
        play(aArt1, in: &stats, times: 20, seconds: 180, at: moment(2025, 6, 15, 22))

        // Jan to Mar is an Aurora era late at night, with Jan 2 as the earliest active day
        play(aArt3, in: &stats, times: 4, seconds: 240, at: moment(2026, 1, 2, 23))
        play(aArt1, in: &stats, times: 6, seconds: 240, at: moment(2026, 1, 10, 23))
        play(aArt3, in: &stats, times: 5, seconds: 240, at: moment(2026, 2, 14, 22))
        play(aArt2, in: &stats, times: 4, seconds: 240, at: moment(2026, 3, 5, 1))

        // Apr to Sep varies the monthly leader to exercise era grouping
        play(bNoArt, in: &stats, times: 6, seconds: 200, at: moment(2026, 4, 8, 23))
        play(c1, in: &stats, times: 4, seconds: 200, at: moment(2026, 5, 12, 23))
        play(d1, in: &stats, times: 3, seconds: 200, at: moment(2026, 6, 18, 22))
        play(bNoArt, in: &stats, times: 6, seconds: 200, at: moment(2026, 7, 19, 23))
        play(b1, in: &stats, times: 6, seconds: 200, at: moment(2026, 8, 20, 23))
        play(e1, in: &stats, times: 3, seconds: 200, at: moment(2026, 9, 9, 23))

        // Nov 1 to 5 makes a five-day streak, with Nov 3 as the biggest day inside the daily window
        play(aArt3, in: &stats, times: 2, seconds: 180, at: moment(2026, 11, 1, 23))
        play(aArt1, in: &stats, times: 2, seconds: 180, at: moment(2026, 11, 2, 23))
        play(aArt1, in: &stats, times: 15, seconds: 300, at: moment(2026, 11, 3, 23))
        play(b1, in: &stats, times: 3, seconds: 180, at: moment(2026, 11, 3, 22))
        play(c1, in: &stats, times: 2, seconds: 180, at: moment(2026, 11, 4, 23))
        play(d1, in: &stats, times: 2, seconds: 180, at: moment(2026, 11, 5, 23))
        // Dec activity
        play(aArt3, in: &stats, times: 3, seconds: 240, at: moment(2026, 12, 10, 0))

        let story = try #require(stats.yearStory(for: 2026, now: moment(2027, 1, 5), calendar: calendar))
        #expect(story.year == 2026)
        #expect(
            story.availableSlides == [
                .cover, .totals, .firstPlay, .topSongs, .topArtists, .topAlbums,
                .monthlyArc, .biggestDay, .rhythm, .consistency, .persona, .finale,
            ],
            "full active year unlocks all 12 slides in 3-act order"
        )
        #expect(story.availableSlides == ReplayStorySlide.allCases)
        #expect(story.uniqueSongs == 8)
        #expect(story.uniqueArtists == 5)
        #expect(story.topAlbums.count == 3)
        #expect(story.totalPlays == 76)
        #expect(story.totalMinutes > 0)
        // 2026 heard 17,360s against 2025's 3,600s
        #expect(stats.totalSeconds(for: 2026) == 17_360)
        #expect(stats.totalSeconds(for: 2025) == 3_600)
        #expect(story.yearOverYear?.change == Double(17_360 - 3_600) / 3_600)

        // Top artists include browse-ID-less Cobalt and resolve fallback art for Boreal past nil-art top track
        #expect(story.topArtists.count == 5)
        let topArtist = try #require(story.topArtists.first)
        #expect(topArtist.name == "Aurora")
        #expect(topArtist.id == "aurora")
        #expect(topArtist.thumbnail == Thumbnail.resized("https://lh3.googleusercontent.com/artA1=w120-h120-l80-rj", edge: Thumbnail.card))
        let boreal = try #require(story.topArtists.first { $0.name == "Boreal" })
        #expect(boreal.thumbnail == Thumbnail.resized("https://lh3.googleusercontent.com/artB1=w120-h120-l80-rj", edge: Thumbnail.card))
        let cobalt = try #require(story.topArtists.first { $0.name == "Cobalt" })
        #expect(cobalt.id == "cobalt")

        // Top albums carry artist name, unique song count and resized art
        let topAlbum = try #require(story.topAlbums.first)
        #expect(topAlbum.id == "albA" && topAlbum.artistName == "Aurora")
        #expect(topAlbum.uniqueSongs == 3)
        #expect(topAlbum.thumbnail != nil)

        // Monthly arc and eras
        #expect(story.months.count == 12)
        #expect(story.monthWideNames.count == 12)
        #expect(story.monthShortNames == Array(calendar.shortStandaloneMonthSymbols.prefix(12)))
        #expect(story.monthNarrowNames.count == 12)
        #expect(story.busiestMonthIndex == 10, "November has the binge day")
        #expect(story.months.count { $0.minutes > 0 } == 11, "October was silent")
        // Seven runs coalesce Apr-Jun, then the quietest pair Jul-Sep merges, and silent October splits the Aurora runs
        let eras: [ReplayYearStory.ListeningEra] = [
            .init(id: 0, startMonth: 1, endMonth: 3, kind: .artist("Aurora")),
            .init(id: 1, startMonth: 4, endMonth: 6, kind: .exploration),
            .init(id: 2, startMonth: 7, endMonth: 9, kind: .exploration),
            .init(id: 3, startMonth: 11, endMonth: 12, kind: .artist("Aurora")),
        ]
        #expect(story.eras == eras)

        // Biggest day has verified `daily` detail
        let binge = try #require(story.biggestDay)
        #expect(binge.date == moment(2026, 11, 3, 0))
        #expect(binge.trackScope == .thatDay)
        #expect(binge.plays == 18)
        #expect(binge.topTrack?.id == "a1")

        // Opening track falls back to the month top because Jan 2 was pruned from daily over a hundred days before Dec 10
        let opening = try #require(story.openingTrack)
        #expect(opening.precision == .firstActiveDayMonthTop)
        #expect(opening.month == 1)
        #expect(opening.date == moment(2026, 1, 2, 0))
        #expect(opening.track.id == "a1")

        // 24h rhythm
        let rhythm = try #require(story.rhythm)
        #expect(rhythm.normalisedHours.count == 24)
        #expect(rhythm.peakHour == 23)
        #expect(rhythm.normalisedHours[23] == 1.0)
        #expect(rhythm.lateNightPersonaShare > 0.8)

        // Weekly acoustic pulse and streak range
        let consistency = try #require(story.consistency)
        #expect(consistency.elapsedDays == 365)
        #expect(consistency.weeklyIntensity.count == ReplayStats.YearGrid(year: 2026, calendar: calendar)?.weekCount)
        #expect(consistency.weeklyIntensity.max() == 1.0)
        #expect(consistency.weeklyIntensity.allSatisfy { (0.0...1.0).contains($0) })
        #expect(consistency.longestStreak == 5)
        let streakRange = try #require(consistency.streakWeekRange)
        #expect(streakRange.lowerBound >= 0 && streakRange.upperBound < consistency.weeklyIntensity.count)
        #expect(streakRange.allSatisfy { consistency.weeklyIntensity[$0] > 0 })

        // Persona and non-conflicting secondary traits
        let persona = try #require(story.persona)
        #expect(persona.primary.kind == .nightOwl)
        #expect(persona.secondary.count <= 2)
        #expect(!persona.secondary.contains { $0.kind == .earlyBird }, "conflicting traits are filtered out")
        #expect(persona.secondary.allSatisfy { $0.score >= 0.25 })

        // Single-tier artwork manifest uses cardEdge for heroes and smallEdge for supporting tiles, never playerEdge
        let coverArt = story.artworks(for: .cover)
        #expect(!coverArt.isEmpty && coverArt.allSatisfy { $0.pixelEdge == ImagePipeline.cardEdge })
        #expect(story.artworks(for: .firstPlay).first?.pixelEdge == ImagePipeline.cardEdge)
        let monthlyArt = story.artworks(for: .monthlyArc)
        #expect(monthlyArt.count == 7, "peak month first followed by distinct active month covers in calendar order")
        #expect(monthlyArt.first?.canonicalKey == "https://lh3.googleusercontent.com/artA1")
        #expect(monthlyArt.allSatisfy { $0.pixelEdge == ImagePipeline.smallEdge })
        #expect(
            monthlyArt.map(\.canonicalKey) == [
                "https://lh3.googleusercontent.com/artA1",
                "https://lh3.googleusercontent.com/artA3",
                "https://lh3.googleusercontent.com/artA2",
                "https://lh3.googleusercontent.com/artC1",
                "https://lh3.googleusercontent.com/artD1",
                "https://lh3.googleusercontent.com/artB1",
                "https://lh3.googleusercontent.com/artE1",
            ]
        )
        #expect(story.artworks(for: .biggestDay).first?.pixelEdge == ImagePipeline.cardEdge)
        let topSongArt = story.artworks(for: .topSongs)
        #expect(topSongArt.first?.pixelEdge == ImagePipeline.cardEdge)
        #expect(topSongArt.dropFirst().allSatisfy { $0.pixelEdge == ImagePipeline.smallEdge })
        #expect(story.artworks(for: .topArtists).first?.pixelEdge == ImagePipeline.cardEdge)
        #expect(story.artworks(for: .topAlbums).first?.pixelEdge == ImagePipeline.cardEdge)
        #expect(story.artworks(for: .totals).isEmpty)
        #expect(story.artworks(for: .rhythm).isEmpty)
        #expect(story.artworks(for: .consistency).isEmpty)
        #expect(story.artworks(for: .persona).isEmpty)
        let finaleArt = story.artworks(for: .finale)
        #expect(finaleArt.first?.pixelEdge == ImagePipeline.cardEdge)
        #expect(finaleArt.dropFirst().allSatisfy { $0.pixelEdge == ImagePipeline.smallEdge })
    }

    @Test func biggestDayWithoutDailyFallsBackToMonthTop() throws {
        var stats = ReplayStats()
        let winterSong = track("w1", title: "Winter", thumbnail: "https://lh3.googleusercontent.com/winter=w120-h120-l80-rj")
        let autumnSong = track("au1", title: "Autumn", thumbnail: "https://lh3.googleusercontent.com/autumn=w120-h120-l80-rj")
        // Big day in February, followed by a play over a hundred days later in December that prunes February from `daily`
        play(winterSong, in: &stats, times: 12, seconds: 300, at: moment(2026, 2, 10, 15))
        play(autumnSong, in: &stats, times: 1, seconds: 120, at: moment(2026, 12, 15, 15))

        let story = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        let binge = try #require(story.biggestDay)
        #expect(binge.date == moment(2026, 2, 10, 0))
        #expect(binge.trackScope == .thatMonth)
        #expect(binge.plays == nil, "never fabricate a day's play count once pruned from daily")
        #expect(binge.topTrack?.id == "w1")
    }

    @Test func leapYearIndexesFeb29AndWeekCountAccurately() throws {
        var stats = ReplayStats()
        let song = track("leap", title: "Leap")
        play(song, in: &stats, times: 2, seconds: 300, at: moment(2024, 2, 29, 10))
        play(song, in: &stats, times: 1, seconds: 120, at: moment(2024, 3, 1, 10))
        play(song, in: &stats, times: 1, seconds: 120, at: moment(2024, 12, 31, 10))

        var sundayFirst = calendar
        sundayFirst.firstWeekday = 1
        let grid2024 = try #require(ReplayStats.YearGrid(year: 2024, calendar: sundayFirst))
        #expect(grid2024.jan1WeekdayOffset == 1)
        #expect(grid2024.weekCount == 53)
        let story = try #require(stats.yearStory(for: 2024, now: moment(2025, 1, 1), calendar: sundayFirst))
        let consistency = try #require(story.consistency)
        #expect(consistency.elapsedDays == 366)
        #expect(consistency.weeklyIntensity.count == 53)
        #expect(consistency.weeklyIntensity[8] == 1.0)
        #expect(consistency.streakWeekRange == 8...8)
        #expect(consistency.longestStreak == 2, "Feb 29 to Mar 1 is a 2-day streak")

        // 2028 starts on Saturday so offset is 6 when Sunday is first, spanning 54 weeks
        let grid2028 = try #require(ReplayStats.YearGrid(year: 2028, calendar: sundayFirst))
        #expect(grid2028.jan1WeekdayOffset == 6)
        #expect(grid2028.weekCount == 54)
        var stats2028 = ReplayStats()
        play(song, in: &stats2028, times: 2, seconds: 180, at: moment(2028, 2, 29, 12), calendar: sundayFirst)
        let story2028 = try #require(stats2028.yearStory(for: 2028, now: moment(2028, 12, 31), calendar: sundayFirst))
        let consistency2028 = try #require(story2028.consistency)
        #expect(consistency2028.elapsedDays == 366)
        #expect(consistency2028.weeklyIntensity.count == 54)
        #expect(consistency2028.weeklyIntensity[9] == 1.0)
        #expect(consistency2028.streakWeekRange == nil)
    }

    @Test func sparseSinglePlayYearSkipsMultiDayAndPersonaSlides() throws {
        var stats = ReplayStats()
        let only = track("only", title: "Solo", thumbnail: "https://lh3.googleusercontent.com/solo=w120-h120-l80-rj")
        play(only, in: &stats, times: 1, seconds: 180, at: moment(2026, 6, 4, 14))

        let story = try #require(stats.yearStory(for: 2026, now: moment(2026, 6, 10), calendar: calendar))
        #expect(story.openingTrack?.precision == .exactDaySingleTrack)
        #expect(story.openingTrack?.date == moment(2026, 6, 4, 0))
        #expect(story.persona == nil, "below 5 plays and 10 minutes honesty floor")
        #expect(story.eras.count == 1)
        #expect(story.consistency?.streakWeekRange == nil)
        #expect(story.availableSlides == [.cover, .totals, .firstPlay, .topSongs, .monthlyArc, .rhythm, .finale])

        // Adding a second distinct track on that same first day switches precision to `.exactDayTopTrack`
        let second = track("second", title: "Second")
        play(second, in: &stats, times: 2, seconds: 120, at: moment(2026, 6, 4, 15))
        let updated = try #require(stats.yearStory(for: 2026, now: moment(2026, 6, 10), calendar: calendar))
        #expect(updated.openingTrack?.precision == .exactDayTopTrack)
        #expect(updated.openingTrack?.track.id == "second")
    }

    @Test func legacyFileWithoutDaysOrHoursDegradesGracefully() throws {
        let json = """
        {
            "months": [
                {
                    "key": {"year": 2026, "month": 4},
                    "songs": {
                        "s1": {"plays": 12, "seconds": 2400},
                        "s2": {"plays": 3, "seconds": 600}
                    }
                },
                {
                    "key": {"year": 2026, "month": 2},
                    "songs": {
                        "s1": {"plays": 8, "seconds": 1600}
                    }
                }
            ],
            "tracks": {
                "s1": {"title": "Legacy Hit", "artists": [{"id": "UC1", "name": "Old Guard"}]},
                "s2": {"title": "Deep Cut", "artists": [{"id": "UC1", "name": "Old Guard"}]}
            }
        }
        """
        let stats = try JSONDecoder().decode(ReplayStats.self, from: Data(json.utf8))
        let story = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))

        #expect(story.consistency == nil)
        #expect(story.biggestDay == nil)
        #expect(story.rhythm == nil)
        #expect(!story.availableSlides.contains(.biggestDay))
        #expect(!story.availableSlides.contains(.consistency))
        #expect(!story.availableSlides.contains(.rhythm))

        let opening = try #require(story.openingTrack)
        #expect(opening.precision == .firstActiveMonthTop)
        #expect(opening.date == nil)
        #expect(opening.month == 2)
        #expect(opening.track.id == "s1")

        let persona = try #require(story.persona)
        let forbidden: Set<ReplayYearStory.PersonaKind> = [.nightOwl, .earlyBird, .streakKeeper, .marathonListener]
        #expect(!forbidden.contains(persona.primary.kind), "hourly and daily personas must stay gated off on legacy files")
        #expect(persona.secondary.allSatisfy { !forbidden.contains($0.kind) })
    }

    @Test func deterministicTieBreakingAndCanonicalArtworkDeduplication() throws {
        var stats = ReplayStats()
        let sameArtist = ArtistRef(id: "UCtie", name: "Mirror")
        // Same title and identical tally across two song IDs, plus FIFE size variants of one image
        let first = track(
            "id_a",
            title: "Same Title",
            artists: [sameArtist],
            thumbnail: "https://lh3.googleusercontent.com/sharedCover=w120-h120-l80-rj"
        )
        let second = track(
            "id_b",
            title: "Same Title",
            artists: [sameArtist],
            thumbnail: "//lh3.googleusercontent.com/sharedCover=w544-h544-l80-rj"
        )
        let third = track(
            "id_c",
            title: "Unique",
            artists: [sameArtist],
            thumbnail: "https://lh3.googleusercontent.com/distinctCover=w240-h240-l80-rj"
        )
        play(second, in: &stats, times: 3, seconds: 180, at: moment(2026, 5, 1, 10))
        play(first, in: &stats, times: 3, seconds: 180, at: moment(2026, 5, 2, 10))
        play(third, in: &stats, times: 2, seconds: 180, at: moment(2026, 5, 3, 10))

        #expect(
            ImagePipeline.canonicalKey("https://lh3.googleusercontent.com/sharedCover=w120-h120-l80-rj")
                == ImagePipeline.canonicalKey("//lh3.googleusercontent.com/sharedCover=w544-h544-l80-rj")
        )

        let story = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        #expect(story.topSongs.map(\.id) == ["id_a", "id_b", "id_c"], "same title and tally breaks deterministically by ID")
        #expect(story.collageThumbnails.count == 2, "FIFE variants dedupe by canonical key")
        #expect(story.finaleThumbnails.count == 2)

        let topSongArt = story.artworks(for: .topSongs)
        #expect(topSongArt.count == 2, "topSongs manifest dedupes canonical duplicates while keeping max edge")
        #expect(topSongArt[0].canonicalKey == "https://lh3.googleusercontent.com/sharedCover")
        #expect(topSongArt[0].pixelEdge == ImagePipeline.cardEdge)
        #expect(topSongArt[1].canonicalKey == "https://lh3.googleusercontent.com/distinctCover")
        #expect(topSongArt[1].pixelEdge == ImagePipeline.smallEdge)
    }

    @Test func handlesThirteenthMonthAndMissingTrackSafely() throws {
        let json = """
        {
            "months": [
                {
                    "key": {"year": 2026, "month": 13},
                    "songs": {"ghost": {"plays": 2, "seconds": 300}},
                    "total": {"plays": 2, "seconds": 300}
                },
                {
                    "key": {"year": 2026, "month": 1},
                    "songs": {"real": {"plays": 1, "seconds": 180}},
                    "total": {"plays": 1, "seconds": 180}
                }
            ],
            "tracks": {
                "real": {"title": "Real Track"}
            }
        }
        """
        let stats = try JSONDecoder().decode(ReplayStats.self, from: Data(json.utf8))
        let story = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        #expect(story.totalPlays == 3)
        #expect(story.totalMinutes == 8)
        #expect(story.months.count == 12)
        #expect(story.topSongs.map(\.id) == ["real"])
    }

    @Test func biggestDayUsesNoneScopeWhenDailyTrackIsMissingFromCatalogue() throws {
        let dayKey = try #require(ReplayStats.dayNumber(year: 2026, month: 3, day: 1, calendar: calendar))
        let json = """
        {
            "months": [
                {
                    "key": {"year": 2026, "month": 3},
                    "songs": {"ghost": {"plays": 4, "seconds": 900}},
                    "total": {"plays": 5, "seconds": 1020},
                    "days": [900, 120]
                }
            ],
            "daily": [
                {
                    "key": \(dayKey),
                    "songs": {"ghost": {"plays": 4, "seconds": 900}},
                    "total": {"plays": 4, "seconds": 900}
                }
            ],
            "tracks": {}
        }
        """
        let stats = try JSONDecoder().decode(ReplayStats.self, from: Data(json.utf8))
        let story = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        let binge = try #require(story.biggestDay)
        #expect(binge.topTrack == nil)
        #expect(binge.trackScope == .none, "never claim thatDay when no track resolved")
        #expect(binge.plays == 4)
    }

    @Test func personaClampsSharePercentagesWhenSongPlaysExceedMonthTotal() throws {
        // Corrupt or hand-edited file where a song's play count exceeds the month's recorded total
        let json = """
        {
            "months": [
                {
                    "key": {"year": 2026, "month": 5},
                    "songs": {
                        "s1": {"plays": 20, "seconds": 2400},
                        "s2": {"plays": 5, "seconds": 600},
                        "s3": {"plays": 5, "seconds": 600}
                    },
                    "total": {"plays": 10, "seconds": 3600}
                }
            ],
            "tracks": {
                "s1": {"title": "Loop", "artists": [{"id": "UC1", "name": "Solo"}], "album": {"id": "alb1", "name": "LP"}},
                "s2": {"title": "Two", "artists": [{"id": "UC1", "name": "Solo"}], "album": {"id": "alb1", "name": "LP"}},
                "s3": {"title": "Three", "artists": [{"id": "UC1", "name": "Solo"}], "album": {"id": "alb1", "name": "LP"}}
            }
        }
        """
        let stats = try JSONDecoder().decode(ReplayStats.self, from: Data(json.utf8))
        let story = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        let persona = try #require(story.persona)
        let shares = ([persona.primary] + persona.secondary).compactMap { trait -> Int? in
            switch trait.evidence {
            case .topSongReplay(_, _, let sharePercent), .topAlbumShare(_, _, let sharePercent):
                sharePercent
            case .topArtistDominance(_, let sharePercent, _):
                sharePercent
            default:
                nil
            }
        }
        try #require(!shares.isEmpty, "a share-based trait must be present for the clamp to be checked")
        #expect(shares.allSatisfy { $0 <= 100 })
    }

    @Test func partDetailedYearDropsDayInsightsAndFallsBackToFirstMonth() throws {
        // Jan-Nov kept only totals, as day detail began in December
        let totalOnly = (1...11).reversed().map { month in
            """
            {"key": {"year": 2026, "month": \(month)}, "songs": {"m\(month)": {"plays": 5, "seconds": 1200}},
             "total": {"plays": 5, "seconds": 1200}}
            """
        }
        let titles = (1...12).map { "\"m\($0)\": {\"title\": \"Month \($0)\"}" }
        let json = """
        {
            "months": [
                {
                    "key": {"year": 2026, "month": 12},
                    "songs": {"m12": {"plays": 40, "seconds": 36000}},
                    "total": {"plays": 40, "seconds": 36000},
                    "days": [0, 0, 0, 0, 0, 9000, 9000, 9000, 9000]
                },
                \(totalOnly.joined(separator: ", "))
            ],
            "tracks": {\(titles.joined(separator: ", "))}
        }
        """
        let stats = try JSONDecoder().decode(ReplayStats.self, from: Data(json.utf8))
        let story = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))

        let opening = try #require(story.openingTrack)
        #expect(opening.precision == .firstActiveMonthTop)
        #expect(opening.date == nil, "December's first kept day isn't the year's first play")
        #expect(opening.month == 1)
        #expect(opening.track.id == "m1")

        #expect(story.biggestDay == nil)
        #expect(story.consistency == nil)
        #expect(!story.availableSlides.contains(.biggestDay))
        #expect(!story.availableSlides.contains(.consistency))

        let persona = try #require(story.persona)
        let dayBased: Set<ReplayYearStory.PersonaKind> = [.streakKeeper, .marathonListener]
        #expect(([persona.primary] + persona.secondary).allSatisfy { !dayBased.contains($0.kind) })
    }

    @Test func artistsSharingAChannelKeepUniqueIDs() throws {
        var stats = ReplayStats()
        let first = ArtistRef(id: "UCsame", name: "Alias One")
        let second = ArtistRef(id: "UCsame", name: "Alias Two")
        play(track("x1", artists: [first]), in: &stats, times: 3, at: moment(2026, 5, 1))
        play(track("x2", artists: [second]), in: &stats, times: 2, at: moment(2026, 5, 2))

        let story = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        let ids = story.topArtists.map(\.id)
        #expect(ids == ["alias one", "alias two"])
        #expect(Set(ids).count == ids.count)
    }

    @Test func finaleArtworkManifestUsesCardHeroAndSmallMosaicTiles() throws {
        var stats = ReplayStats()
        // Five solo hits from five artists fill all five finale bento slots
        for index in 1...5 {
            let other = ArtistRef(id: "UCo\(index)", name: "Other \(index)")
            let hit = track(
                "hit\(index)",
                title: "Hit \(index)",
                artists: [other],
                thumbnail: "https://lh3.googleusercontent.com/hit\(index)=w240-h240-l80-rj"
            )
            play(hit, in: &stats, times: 10, seconds: 180, at: moment(2026, 5, index, 14))
        }

        let story = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        #expect(story.finaleThumbnails.count == 5)

        let finaleArt = story.artworks(for: .finale)
        #expect(finaleArt.count == 5, "bento mosaic holds one cardEdge hero and four smallEdge tiles")
        #expect(finaleArt.first?.pixelEdge == ImagePipeline.cardEdge)
        #expect(finaleArt.dropFirst().allSatisfy { $0.pixelEdge == ImagePipeline.smallEdge })
    }

    @Test func gregorianFastPathMatchesGeneralCalendarCalculation() throws {
        var iso = Calendar(identifier: .iso8601)
        iso.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        iso.locale = Locale(identifier: "en_GB")
        iso.firstWeekday = 2

        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        gregorian.locale = Locale(identifier: "en_GB")
        gregorian.firstWeekday = 2

        // Cover common, leap, century non-leap and four-hundred-year leap years
        for year in [2000, 2024, 2026, 2028, 2100] {
            let fast = try #require(ReplayStats.YearGrid(year: year, calendar: gregorian))
            let slow = try #require(ReplayStats.YearGrid(year: year, calendar: iso))
            #expect(fast.daysInYear == slow.daysInYear)
            #expect(fast.jan1WeekdayOffset == slow.jan1WeekdayOffset)
            #expect(fast.weekCount == slow.weekCount)
            #expect(fast.monthStartOffsets == slow.monthStartOffsets)
            #expect(fast.monthDayCounts == slow.monthDayCounts)
            #expect(fast.monthShortNames == slow.monthShortNames)
        }

        // Non-Gregorian calendars take the fallback path and preserve their own short month symbols
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        var stats = ReplayStats()
        let song = track("buddhist", title: "Lotus", artists: [ArtistRef(id: "UCb", name: "River")])
        let date = try #require(buddhist.date(from: DateComponents(year: 2569, month: 4, day: 15, hour: 10)))
        let now = try #require(buddhist.date(from: DateComponents(year: 2569, month: 12, day: 31, hour: 10)))
        play(song, in: &stats, times: 2, seconds: 180, at: date, calendar: buddhist)
        let story = try #require(stats.yearStory(for: 2569, now: now, calendar: buddhist))
        #expect(story.year == 2569)
        #expect(story.monthShortNames == Array(buddhist.shortStandaloneMonthSymbols.prefix(12)))
        #expect(story.consistency?.elapsedDays == 365)
        #expect(story.consistency?.weeklyIntensity.count == ReplayStats.YearGrid(year: 2569, calendar: buddhist)?.weekCount)

        var persian = Calendar(identifier: .persian)
        persian.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        persian.locale = Locale(identifier: "en_GB")
        var persianStats = ReplayStats()
        let persianDate = try #require(persian.date(from: DateComponents(year: 1404, month: 1, day: 15, hour: 10)))
        let persianNow = try #require(persian.date(from: DateComponents(year: 1404, month: 12, day: 20, hour: 10)))
        play(song, in: &persianStats, times: 2, seconds: 180, at: persianDate, calendar: persian)
        let persianStory = try #require(persianStats.yearStory(for: 1404, now: persianNow, calendar: persian))
        #expect(persianStory.monthShortNames == Array(persian.shortStandaloneMonthSymbols.prefix(12)))
        #expect(persianStory.monthShortNames.first == persian.shortStandaloneMonthSymbols.first)
    }

    @Test func weeklyIntensityAndCrossWeekStreakRangeMatchCalendarWeeks() throws {
        var sundayFirst = calendar
        sundayFirst.firstWeekday = 1
        var stats = ReplayStats()
        let song = track("w", title: "Cadence")

        // Jan 1 2026 is Thursday so offset is 4, putting Jan 2 and 3 in week 0 and Jan 4 and 5 in week 1
        play(song, in: &stats, times: 1, seconds: 300, at: moment(2026, 1, 2, 12), calendar: sundayFirst)
        play(song, in: &stats, times: 1, seconds: 300, at: moment(2026, 1, 3, 12), calendar: sundayFirst)
        play(song, in: &stats, times: 1, seconds: 600, at: moment(2026, 1, 4, 12), calendar: sundayFirst)
        play(song, in: &stats, times: 1, seconds: 600, at: moment(2026, 1, 5, 12), calendar: sundayFirst)
        // Isolated quieter play in March
        play(song, in: &stats, times: 1, seconds: 300, at: moment(2026, 3, 10, 12), calendar: sundayFirst)

        let story = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: sundayFirst))
        let consistency = try #require(story.consistency)
        #expect(consistency.longestStreak == 4)
        #expect(consistency.streakWeekRange == 0...1)
        #expect(consistency.weeklyIntensity.count == 53)
        #expect(consistency.weeklyIntensity[0] == 0.5)
        #expect(consistency.weeklyIntensity[1] == 1.0)
        #expect(consistency.weeklyIntensity[2] == 0.0)
    }

    @Test func activeDaysCountAgainstTheDaysSoFarInAYearInProgress() throws {
        var stats = ReplayStats()
        let song = track("d", title: "Daily")
        // Every day up to 14 December reads 348 of 348, not 348 of 365
        for offset in 0..<348 {
            let date = try #require(calendar.date(byAdding: .day, value: offset, to: moment(2026, 1, 1)))
            play(song, in: &stats, at: date)
        }
        let consistency = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 14, 18), calendar: calendar)?.consistency)
        #expect(consistency.activeDays == 348)
        #expect(consistency.elapsedDays == 348)

        // A play logged past today after a time zone change never shows more active days than elapsed
        play(song, in: &stats, at: moment(2026, 12, 15))
        let ahead = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 14, 18), calendar: calendar)?.consistency)
        #expect(ahead.activeDays == 349)
        #expect(ahead.elapsedDays == 349)
    }

    @Test func comparatorTopBreaksTiesByTitleThenIDInEveryBranch() {
        struct Entry: Equatable {
            let title: String
            let id: String
        }
        let tally = ReplayStats.Tally(plays: 3, seconds: 300)
        let high = ReplayStats.Tally(plays: 5, seconds: 500)
        let items: [ReplayStats.Ranked<Entry>] = [
            .init(item: .init(title: "Same", id: "id_c"), tally: tally),
            .init(item: .init(title: "Same", id: "id_a"), tally: tally),
            .init(item: .init(title: "Alpha", id: "id_z"), tally: tally),
            .init(item: .init(title: "Same", id: "id_b"), tally: tally),
            .init(item: .init(title: "Winner", id: "id_w"), tally: high),
        ]
        let order: (Entry, Entry) -> Bool = { a, b in
            a.title != b.title ? a.title < b.title : a.id < b.id
        }

        let top1 = ReplayStats.top(items, 1, by: order)
        #expect(top1.map(\.item.id) == ["id_w"])

        let top4 = ReplayStats.top(items, 4, by: order)
        #expect(top4.map(\.item.id) == ["id_w", "id_z", "id_a", "id_b"])

        // Also exercise the full-sort branch above sixty-four items
        let top100 = ReplayStats.top(items, 100, by: order)
        #expect(top100.map(\.item.id) == ["id_w", "id_z", "id_a", "id_b", "id_c"])
    }

    @Test func precomputedYearOverYearAndMultiArtistDeduplication() throws {
        var stats = ReplayStats()
        let album = AlbumRef(id: "albMulti", name: "Split LP")
        // Two-artist duplicate with differing case and three-artist track with duplicate
        let dualDup = track(
            "d1",
            title: "Duet",
            artists: [ArtistRef(id: "UC1", name: "Nova"), ArtistRef(id: "UC1b", name: "nova")],
            album: album
        )
        let trioDup = track(
            "t1",
            title: "Trio",
            artists: [
                ArtistRef(id: "UC1", name: "Nova"),
                ArtistRef(id: "UC2", name: "Vega"),
                ArtistRef(id: "UC2b", name: "VEGA"),
                ArtistRef(id: "UC3", name: "Lyra"),
            ],
            album: album
        )
        // Prior year baseline above the comparison floor so omitting yearOverYear computes a real delta while an explicit nil skips the scan
        play(dualDup, in: &stats, times: 1, seconds: 60, at: moment(2024, 12, 20, 14))
        play(dualDup, in: &stats, times: 20, seconds: 180, at: moment(2025, 4, 1, 14))
        // Spread plays across two months so cached song artists reuse lowercased keys across months and the year pass
        play(dualDup, in: &stats, times: 1, seconds: 180, at: moment(2026, 4, 1, 14))
        play(dualDup, in: &stats, times: 1, seconds: 180, at: moment(2026, 5, 1, 14))
        play(trioDup, in: &stats, times: 3, seconds: 180, at: moment(2026, 4, 2, 14))

        let story = try #require(
            stats.yearStory(for: 2026, now: moment(2027, 1, 5), calendar: calendar, yearOverYear: 0.42)
        )
        #expect(story.yearOverYear?.change == 0.42)
        let skipped = try #require(
            stats.yearStory(for: 2026, now: moment(2027, 1, 5), calendar: calendar, yearOverYear: .some(nil))
        )
        #expect(skipped.yearOverYear == nil, "explicit .some(nil) skips recomputing change(of:)")
        let computed = try #require(
            stats.yearStory(for: 2026, now: moment(2027, 1, 5), calendar: calendar)
        )
        #expect(computed.yearOverYear?.change == Double(900 - 3_600) / 3_600, "omitted yearOverYear still calculates the prior-year delta")
        let nova = try #require(story.topArtists.first { $0.id == "nova" })
        #expect(nova.plays == 5, "duplicate artist entries on a track count once")
        let vega = try #require(story.topArtists.first { $0.id == "vega" })
        #expect(vega.plays == 3)
        let topAlbum = try #require(story.topAlbums.first)
        #expect(topAlbum.uniqueSongs == 2)
    }

    @Test func collageAndFinaleThumbnailsFallBackPastSharedSongCovers() throws {
        var stats = ReplayStats()
        // Forty-eight top songs sharing only four covers, so collage must fall through to lower-ranked albums
        for index in 1...48 {
            let song = track(
                "top\(index)",
                title: "Top \(index)",
                thumbnail: "https://lh3.googleusercontent.com/shared\(index % 4)=w120-h120-l80-rj"
            )
            play(song, in: &stats, times: 10, seconds: 180, at: moment(2026, 5, (index % 28) + 1, 12))
        }
        for index in 1...14 {
            let song = track(
                "albSong\(index)",
                title: "Album Track \(index)",
                album: AlbumRef(id: "alb\(index)", name: "Album \(index)"),
                thumbnail: "https://lh3.googleusercontent.com/albumCover\(index)=w120-h120-l80-rj"
            )
            play(song, in: &stats, times: 2, seconds: 180, at: moment(2026, 6, index, 12))
        }
        let story = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        let collageKeys = story.collageThumbnails.map(ImagePipeline.canonicalKey)
        #expect(story.collageThumbnails.count == 16)
        #expect(Set(collageKeys).count == 16)
        #expect(collageKeys.count { $0.contains("albumCover") } == 12, "twelve album covers fill past the four shared song covers")

        // Finale falls back from topSongs to topAlbums then collage when top five songs share one cover
        var finaleStats = ReplayStats()
        for index in 1...5 {
            let hit = track("f\(index)", title: "Hit \(index)", thumbnail: "https://lh3.googleusercontent.com/sameTop=w120-h120-l80-rj")
            play(hit, in: &finaleStats, times: 10, seconds: 180, at: moment(2026, 5, index, 12))
        }
        play(
            track("a1", title: "Alb1", album: AlbumRef(id: "fa1", name: "FA1"), thumbnail: "https://lh3.googleusercontent.com/fa1=w120-h120-l80-rj"),
            in: &finaleStats, times: 8, seconds: 180, at: moment(2026, 5, 6, 12)
        )
        play(
            track("a2", title: "Alb2", album: AlbumRef(id: "fa2", name: "FA2"), thumbnail: "https://lh3.googleusercontent.com/fa2=w120-h120-l80-rj"),
            in: &finaleStats, times: 7, seconds: 180, at: moment(2026, 5, 7, 12)
        )
        play(
            track("c1", title: "Col1", thumbnail: "https://lh3.googleusercontent.com/fc1=w120-h120-l80-rj"),
            in: &finaleStats, times: 6, seconds: 180, at: moment(2026, 5, 8, 12)
        )
        play(
            track("c2", title: "Col2", thumbnail: "https://lh3.googleusercontent.com/fc2=w120-h120-l80-rj"),
            in: &finaleStats, times: 5, seconds: 180, at: moment(2026, 5, 9, 12)
        )
        let finaleStory = try #require(finaleStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        #expect(
            finaleStory.finaleThumbnails.map(ImagePipeline.canonicalKey) == [
                "https://lh3.googleusercontent.com/sameTop",
                "https://lh3.googleusercontent.com/fa1",
                "https://lh3.googleusercontent.com/fa2",
                "https://lh3.googleusercontent.com/fc1",
                "https://lh3.googleusercontent.com/fc2",
            ]
        )
    }

    @Test func monthlyArcArtworkManifestPrioritisesPeakMonthAndDedupesActiveMonths() throws {
        var stats = ReplayStats()
        let janPeakDup = track("m1", title: "Jan Echo", thumbnail: "//lh3.googleusercontent.com/peakCover=w120-h120-l80-rj")
        let febTrack = track("m2", title: "Feb Song", thumbnail: "https://lh3.googleusercontent.com/febCover=w120-h120-l80-rj")
        let marNoArt = track("m3", title: "Mar Plain", thumbnail: nil)
        let junPeak = track("m6", title: "Jun Peak", thumbnail: "https://lh3.googleusercontent.com/peakCover=w544-h544-l80-rj")
        let augDupFeb = track("m8", title: "Aug Repeat", thumbnail: "//lh3.googleusercontent.com/febCover=w544-h544-l80-rj")
        let novTrack = track("m11", title: "Nov Song", thumbnail: "https://lh3.googleusercontent.com/novCover=w240-h240-l80-rj")

        // June is busiest, January shares its canonical cover, August repeats February, March lacks art and other months stay quiet
        play(janPeakDup, in: &stats, times: 2, seconds: 180, at: moment(2026, 1, 10, 12))
        play(febTrack, in: &stats, times: 2, seconds: 180, at: moment(2026, 2, 10, 12))
        play(marNoArt, in: &stats, times: 2, seconds: 180, at: moment(2026, 3, 10, 12))
        play(junPeak, in: &stats, times: 8, seconds: 240, at: moment(2026, 6, 10, 12))
        play(augDupFeb, in: &stats, times: 2, seconds: 180, at: moment(2026, 8, 10, 12))
        play(novTrack, in: &stats, times: 2, seconds: 180, at: moment(2026, 11, 10, 12))

        let story = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        #expect(story.busiestMonthIndex == 5)
        let manifest = story.artworks(for: .monthlyArc)
        #expect(
            manifest.map(\.canonicalKey) == [
                "https://lh3.googleusercontent.com/peakCover",
                "https://lh3.googleusercontent.com/febCover",
                "https://lh3.googleusercontent.com/novCover",
            ]
        )
        #expect(manifest.allSatisfy { $0.pixelEdge == ImagePipeline.smallEdge })

        // Single active month produces one small-edge entry with no duplicates
        var singleMonthStats = ReplayStats()
        play(febTrack, in: &singleMonthStats, times: 3, seconds: 180, at: moment(2026, 2, 5, 12))
        let singleStory = try #require(singleMonthStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        let singleManifest = singleStory.artworks(for: .monthlyArc)
        #expect(singleManifest.count == 1)
        #expect(singleManifest.first?.pixelEdge == ImagePipeline.smallEdge)

        // When the busiest month's top track has no cover, other active months still populate at small edge in month order
        var noPeakArtStats = ReplayStats()
        play(febTrack, in: &noPeakArtStats, times: 2, seconds: 180, at: moment(2026, 2, 5, 12))
        play(marNoArt, in: &noPeakArtStats, times: 9, seconds: 240, at: moment(2026, 3, 5, 12))
        play(novTrack, in: &noPeakArtStats, times: 2, seconds: 180, at: moment(2026, 11, 5, 12))

        let noPeakStory = try #require(noPeakArtStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        #expect(noPeakStory.busiestMonthIndex == 2)
        let noPeakManifest = noPeakStory.artworks(for: .monthlyArc)
        #expect(
            noPeakManifest.map(\.canonicalKey) == [
                "https://lh3.googleusercontent.com/febCover",
                "https://lh3.googleusercontent.com/novCover",
            ]
        )
        #expect(noPeakManifest.allSatisfy { $0.pixelEdge == ImagePipeline.smallEdge })
    }

    @Test func personaConflictsFilterPrimaryAndSecondaryTraits() throws {
        // Both nightOwl and earlyBird qualify, so the runner-up conflicts with primary and is dropped
        var nightFirst = ReplayStats()
        for idx in 1...4 {
            let song = track("n\(idx)")
            play(song, in: &nightFirst, times: idx <= 3 ? 3 : 2, seconds: 180, at: moment(2026, 5, 1, 23))
            play(song, in: &nightFirst, times: idx <= 3 ? 2 : 3, seconds: 180, at: moment(2026, 5, 1, 8))
        }
        let nightPersona = try #require(nightFirst.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(nightPersona.primary.kind == .nightOwl)
        #expect(!nightPersona.secondary.contains { $0.kind == .earlyBird })

        var morningFirst = ReplayStats()
        for idx in 1...4 {
            let song = track("m\(idx)")
            play(song, in: &morningFirst, times: idx <= 3 ? 3 : 2, seconds: 180, at: moment(2026, 5, 1, 8))
            play(song, in: &morningFirst, times: idx <= 3 ? 2 : 3, seconds: 180, at: moment(2026, 5, 1, 23))
        }
        let morningPersona = try #require(morningFirst.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(morningPersona.primary.kind == .earlyBird)
        #expect(!morningPersona.secondary.contains { $0.kind == .nightOwl })

        // Secondary-vs-secondary conflict, primary is nightOwl, secondary #1 is explorer, loyalist and obsessiveLooper are skipped for streakKeeper
        var secondaryConflict = ReplayStats()
        let leadArtist = ArtistRef(id: "UClead", name: "Lead")
        let leadSong = track("lead", title: "Lead Track", artists: [leadArtist])
        play(leadSong, in: &secondaryConflict, times: 3, seconds: 10, at: moment(2026, 1, 1, 23))
        play(leadSong, in: &secondaryConflict, times: 4, seconds: 10, at: moment(2026, 2, 1, 23))
        play(leadSong, in: &secondaryConflict, times: 4, seconds: 10, at: moment(2026, 3, 1, 23))
        for idx in 2...60 {
            let artistIndex = ((idx - 2) % 29) + 2
            let song = track("exp\(idx)", artists: [ArtistRef(id: "UC\(artistIndex)", name: "Artist \(artistIndex)")])
            let date: Date = if idx <= 14 {
                moment(2026, 1, idx, 23)
            } else if idx <= 34 {
                moment(2026, 1, 1, 23)
            } else if idx <= 47 {
                moment(2026, 2, 1, 23)
            } else {
                moment(2026, 3, 1, 23)
            }
            play(song, in: &secondaryConflict, times: 1, seconds: 10, at: date)
        }
        let secPersona = try #require(secondaryConflict.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(secPersona.primary.kind == .nightOwl)
        #expect(secPersona.secondary.map(\.kind) == [.explorer, .streakKeeper])
    }

    @Test func personaScoringCoversAllNineTraitsAndTieBreaks() throws {
        // Early bird
        var earlyStats = ReplayStats()
        play(track("e1"), in: &earlyStats, times: 5, seconds: 10, at: moment(2026, 5, 1, 8))
        play(track("e2"), in: &earlyStats, times: 5, seconds: 10, at: moment(2026, 5, 1, 8))
        let early = try #require(earlyStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(early.primary.kind == .earlyBird)
        #expect(early.primary.evidence == .morningShare(percent: 100, peakHour: 8))

        // Obsessive looper
        var loopStats = ReplayStats()
        play(track("loop", title: "Loop Hit"), in: &loopStats, times: 40, seconds: 10, at: moment(2026, 5, 1, 14))
        let looper = try #require(loopStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(looper.primary.kind == .obsessiveLooper)
        #expect(looper.primary.evidence == .topSongReplay(title: "Loop Hit", plays: 40, sharePercent: 100))

        // Streak keeper
        var streakStats = ReplayStats()
        for dayOffset in 0..<35 {
            let date = try #require(calendar.date(byAdding: .day, value: dayOffset, to: moment(2026, 1, 1, 14)))
            play(track("sk\(dayOffset % 4)"), in: &streakStats, times: 1, seconds: 10, at: date)
        }
        let streak = try #require(streakStats.yearStory(for: 2026, now: moment(2026, 2, 5, 12), calendar: calendar)?.persona)
        #expect(streak.primary.kind == .streakKeeper)
        #expect(streak.primary.evidence == .longestStreak(days: 35, activeDays: 35))

        // Deep diver takes the artist with the most unique songs, then the higher tally, then the earlier name
        var diverStats = ReplayStats()
        let alpha = ArtistRef(id: "UCa", name: "Alpha")
        let beta = ArtistRef(id: "UCb", name: "Beta")
        let omega = ArtistRef(id: "UCo", name: "Omega")
        for idx in 1...28 {
            play(track("al\(idx)", artists: [alpha]), in: &diverStats, times: 5, seconds: 1, at: moment(2026, 5, 1, 14))
            play(track("be\(idx)", artists: [beta]), in: &diverStats, times: 5, seconds: 1, at: moment(2026, 5, 1, 14))
        }
        for idx in 1...20 {
            play(track("om\(idx)", artists: [omega]), in: &diverStats, times: 7, seconds: 1, at: moment(2026, 5, 1, 14))
        }
        let diverNameTie = try #require(diverStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(diverNameTie.primary.kind == .deepDiver)
        #expect(diverNameTie.primary.evidence == .artistDepth(artist: "Alpha", songs: 28, plays: 140))

        play(track("be1", artists: [beta]), in: &diverStats, times: 1, seconds: 1, at: moment(2026, 5, 1, 14))
        let diverTallyTie = try #require(diverStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(diverTallyTie.primary.evidence == .artistDepth(artist: "Beta", songs: 28, plays: 141))

        let gamma = ArtistRef(id: "UCg", name: "Gamma")
        for idx in 1...29 {
            play(track("ga\(idx)", artists: [gamma]), in: &diverStats, times: 1, seconds: 1, at: moment(2026, 5, 1, 14))
        }
        let diverCountWin = try #require(diverStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(diverCountWin.primary.evidence == .artistDepth(artist: "Gamma", songs: 29, plays: 29))

        // Album devotee
        var albumStats = ReplayStats()
        let lp = AlbumRef(id: "lp1", name: "Masterwork")
        for idx in 1...12 {
            let artist = ArtistRef(id: "UC\(idx % 4)", name: "Band \(idx % 4)")
            play(track("lp\(idx)", artists: [artist], album: lp), in: &albumStats, times: 1, seconds: 10, at: moment(2026, 5, 1, 14))
        }
        let devotee = try #require(albumStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(devotee.primary.kind == .albumDevotee)
        #expect(devotee.primary.evidence == .topAlbumShare(album: "Masterwork", plays: 12, sharePercent: 100))

        // Marathon listener
        var marathonStats = ReplayStats()
        for idx in 1...4 {
            play(track("ma\(idx)"), in: &marathonStats, times: 1, seconds: 3_000, at: moment(2026, 5, 1, 14))
            play(track("ma\(idx)"), in: &marathonStats, times: 1, seconds: 7_500, at: moment(2026, 5, 2, 14))
        }
        let marathon = try #require(marathonStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(marathon.primary.kind == .marathonListener)
        #expect(marathon.primary.evidence == .dailyAverage(minutesPerActiveDay: 350, bingeMinutes: 500))

        // Explorer
        var explorerStats = ReplayStats()
        for idx in 1...30 {
            play(
                track("ex\(idx)", artists: [ArtistRef(id: "UCe\(idx)", name: "Solo \(idx)")]),
                in: &explorerStats, times: 1, seconds: 10, at: moment(2026, 5, 1, 14)
            )
        }
        let explorer = try #require(explorerStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(explorer.primary.kind == .explorer)
        #expect(explorer.primary.evidence == .variety(uniqueSongs: 30, uniqueArtists: 30))

        // Loyalist
        var loyalistStats = ReplayStats()
        let devoted = ArtistRef(id: "UCdev", name: "Devoted")
        play(track("l1", artists: [devoted]), in: &loyalistStats, times: 2, seconds: 10, at: moment(2026, 1, 1, 14))
        play(track("l2", artists: [devoted]), in: &loyalistStats, times: 1, seconds: 10, at: moment(2026, 2, 1, 14))
        play(track("l3", artists: [devoted]), in: &loyalistStats, times: 1, seconds: 10, at: moment(2026, 3, 1, 14))
        play(track("l4", artists: [devoted]), in: &loyalistStats, times: 1, seconds: 10, at: moment(2026, 4, 1, 14))
        let loyalist = try #require(loyalistStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(loyalist.primary.kind == .loyalist)
        #expect(loyalist.primary.evidence == .topArtistDominance(artist: "Devoted", sharePercent: 100, eraMonths: 4))
    }

    @Test func explorerNeedsNoveltyNotJustABigLibrary() throws {
        // 2,000 plays of 120 songs by 40 artists, the lead taking 600 and six months, so nothing new was explored
        var stats = ReplayStats()
        let lead = ArtistRef(id: "UClead", name: "Lead")
        for month in 1...6 {
            play(track("lead\(month)", artists: [lead]), in: &stats, times: 100, seconds: 1, at: moment(2026, month, 1, 14))
        }
        for idx in 0..<114 {
            let song = track("o\(idx)", artists: [ArtistRef(id: "UCo\(idx % 39)", name: "Other \(idx % 39)")])
            for month in 1...12 {
                play(song, in: &stats, times: month == 7 && idx < 32 ? 2 : 1, seconds: 1, at: moment(2026, month, 1, 14))
            }
        }
        let story = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        #expect(story.totalPlays == 2_000)
        #expect(story.uniqueSongs == 120)
        #expect(story.uniqueArtists == 40)
        let persona = try #require(story.persona)
        #expect(persona.primary.kind == .loyalist)
        #expect(persona.primary.evidence == .topArtistDominance(artist: "Lead", sharePercent: 30, eraMonths: 6))
    }

    @Test func personaHonestyFloorAndFallbackHandleSparseAndGhostYears() throws {
        // Below floor, four plays and nine minutes
        var belowFloor = ReplayStats()
        play(track("b1"), in: &belowFloor, times: 4, seconds: 135, at: moment(2026, 5, 1, 14))
        #expect(belowFloor.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona == nil)

        // One play of ten minutes clears the minute floor and hits the explorer fallback
        var tenMinutes = ReplayStats()
        play(track("m1"), in: &tenMinutes, times: 1, seconds: 600, at: moment(2026, 5, 1, 14))
        let minPersona = try #require(tenMinutes.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(minPersona.primary.kind == .explorer)
        #expect(minPersona.primary.evidence == .variety(uniqueSongs: 1, uniqueArtists: 0))

        // Five plays of five minutes across four songs clears the play floor and hits the explorer fallback
        var fivePlays = ReplayStats()
        play(track("p1"), in: &fivePlays, times: 2, seconds: 60, at: moment(2026, 5, 1, 14))
        play(track("p2"), in: &fivePlays, times: 1, seconds: 60, at: moment(2026, 5, 1, 14))
        play(track("p3"), in: &fivePlays, times: 1, seconds: 60, at: moment(2026, 5, 1, 14))
        play(track("p4"), in: &fivePlays, times: 1, seconds: 60, at: moment(2026, 5, 1, 14))
        let playPersona = try #require(fivePlays.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(playPersona.primary.kind == .explorer)
        #expect(playPersona.primary.evidence == .variety(uniqueSongs: 4, uniqueArtists: 0))

        // Ghost-only year above the play floor still yields nil persona because zero tracks resolved
        let ghostJSON = """
        {
            "months": [{"key": {"year": 2026, "month": 5}, "songs": {"ghost": {"plays": 10, "seconds": 1200}}, "total": {"plays": 10, "seconds": 1200}}],
            "tracks": {}
        }
        """
        let ghostStats = try JSONDecoder().decode(ReplayStats.self, from: Data(ghostJSON.utf8))
        let ghostStory = try #require(ghostStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        #expect(ghostStory.uniqueSongs == 0)
        #expect(ghostStory.persona == nil)
    }

    @Test func bestWeekdayNameYearGridElapsedDaysAndDSTBoundaries() throws {
        var sundayFirst = Calendar(identifier: .gregorian)
        sundayFirst.timeZone = .gmt
        sundayFirst.locale = Locale(identifier: "en_GB")
        sundayFirst.firstWeekday = 1

        var mondayFirst = sundayFirst
        mondayFirst.firstWeekday = 2

        // 2026-01-04 is Sunday and 2026-01-05 is Monday
        var stats = ReplayStats()
        let song = track("wk")
        play(song, in: &stats, times: 2, seconds: 300, at: moment(2026, 1, 4, 12), calendar: sundayFirst)
        play(song, in: &stats, times: 1, seconds: 120, at: moment(2026, 1, 5, 12), calendar: sundayFirst)
        #expect(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: sundayFirst)?.consistency?.bestWeekdayName == "Sunday")
        #expect(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: mondayFirst)?.consistency?.bestWeekdayName == "Sunday")

        play(song, in: &stats, times: 3, seconds: 300, at: moment(2026, 1, 5, 12), calendar: sundayFirst)
        #expect(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: sundayFirst)?.consistency?.bestWeekdayName == "Monday")
        #expect(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: mondayFirst)?.consistency?.bestWeekdayName == "Monday")

        // Elapsed days across common, leap, past and future years
        let grid2026 = try #require(ReplayStats.YearGrid(year: 2026, calendar: sundayFirst))
        #expect(grid2026.elapsedDays(now: moment(2026, 1, 1, 6), calendar: sundayFirst) == 1)
        #expect(grid2026.elapsedDays(now: moment(2026, 3, 1, 12), calendar: sundayFirst) == 60)
        #expect(grid2026.elapsedDays(now: moment(2026, 12, 31, 23), calendar: sundayFirst) == 365)
        #expect(grid2026.elapsedDays(now: moment(2027, 6, 1, 12), calendar: sundayFirst) == 365)
        #expect(grid2026.elapsedDays(now: moment(2025, 6, 1, 12), calendar: sundayFirst) == 365)

        let grid2024 = try #require(ReplayStats.YearGrid(year: 2024, calendar: sundayFirst))
        #expect(grid2024.elapsedDays(now: moment(2024, 3, 1, 12), calendar: sundayFirst) == 61)
        #expect(grid2024.elapsedDays(now: moment(2024, 12, 31, 23), calendar: sundayFirst) == 366)

        // DST spring-forward and fall-back dates in America/New_York
        var ny = Calendar(identifier: .gregorian)
        ny.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        ny.locale = Locale(identifier: "en_US")
        let gridNY = try #require(ReplayStats.YearGrid(year: 2026, calendar: ny))
        let springForward = try #require(ny.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 12)))
        let afterSpring = try #require(ny.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 12)))
        let fallBack = try #require(ny.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 12)))
        let afterFall = try #require(ny.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 12)))
        #expect(gridNY.elapsedDays(now: springForward, calendar: ny) == 67)
        #expect(gridNY.elapsedDays(now: afterSpring, calendar: ny) == 68)
        #expect(gridNY.elapsedDays(now: fallBack, calendar: ny) == 305)
        #expect(gridNY.elapsedDays(now: afterFall, calendar: ny) == 306)
        let resolvedSpring = try #require(gridNY.resolveDay(66, calendar: ny))
        #expect(resolvedSpring.month == 3 && ny.component(.day, from: resolvedSpring.date) == 8)
        let resolvedFall = try #require(gridNY.resolveDay(304, calendar: ny))
        #expect(resolvedFall.month == 11 && ny.component(.day, from: resolvedFall.date) == 1)
    }

    @Test func consistencyBoundaryWeeksTieBreaksAndNonConsecutiveDays() throws {
        var sundayFirst = calendar
        sundayFirst.firstWeekday = 1
        var mondayFirst = calendar
        mondayFirst.firstWeekday = 2
        let song = track("bd")

        // Dec 29 to 31 in 54-week leap year 2028 touches the final 54th week slot at index 53
        var stats2028 = ReplayStats()
        for day in 29...31 {
            play(song, in: &stats2028, times: 1, seconds: 180, at: moment(2028, 12, day, 12), calendar: sundayFirst)
        }
        let c2028 = try #require(stats2028.yearStory(for: 2028, now: moment(2028, 12, 31), calendar: sundayFirst)?.consistency)
        #expect(c2028.weeklyIntensity.count == 54)
        #expect(c2028.weeklyIntensity[53] > 0)
        #expect(c2028.streakWeekRange == 52...53)

        // Sat Jan 3 to Sun Jan 4 2026 sits in one week under Monday-first but crosses weeks under Sunday-first
        var weekend = ReplayStats()
        play(song, in: &weekend, times: 1, seconds: 180, at: moment(2026, 1, 3, 12), calendar: sundayFirst)
        play(song, in: &weekend, times: 1, seconds: 180, at: moment(2026, 1, 4, 12), calendar: sundayFirst)
        #expect(weekend.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: mondayFirst)?.consistency?.streakWeekRange == 0...0)
        #expect(weekend.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: sundayFirst)?.consistency?.streakWeekRange == 0...1)

        // Equal-length streaks break in favour of the earliest streak
        var tieStats = ReplayStats()
        for day in 2...4 {
            play(song, in: &tieStats, times: 1, seconds: 180, at: moment(2026, 1, day, 12), calendar: mondayFirst)
        }
        for day in 10...12 {
            play(song, in: &tieStats, times: 2, seconds: 180, at: moment(2026, 6, day, 12), calendar: mondayFirst)
        }
        let tieConsistency = try #require(tieStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: mondayFirst)?.consistency)
        #expect(tieConsistency.longestStreak == 3)
        #expect(tieConsistency.streakWeekRange == 0...0)

        // Two non-consecutive active days keep the consistency slide without a streak range
        var spaced = ReplayStats()
        play(song, in: &spaced, times: 1, seconds: 180, at: moment(2026, 5, 1, 12), calendar: mondayFirst)
        play(song, in: &spaced, times: 1, seconds: 180, at: moment(2026, 5, 5, 12), calendar: mondayFirst)
        let spacedStory = try #require(spaced.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: mondayFirst))
        #expect(spacedStory.consistency?.activeDays == 2)
        #expect(spacedStory.consistency?.longestStreak == 1)
        #expect(spacedStory.consistency?.streakWeekRange == nil)
        #expect(spacedStory.availableSlides.contains(.consistency))
    }

    @Test func streakMonthRangeFollowsRealCalendarMonths() throws {
        let song = track("months")

        // 27-28 Feb sits wholly in February, though an even split of the year would light March too
        var february = ReplayStats()
        for day in 27...28 {
            play(song, in: &february, times: 1, seconds: 180, at: moment(2026, 2, day, 12))
        }
        #expect(february.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.consistency?.streakMonthRange == 1...1)

        var crossing = ReplayStats()
        for date in [moment(2026, 1, 30), moment(2026, 1, 31), moment(2026, 2, 1), moment(2026, 2, 2)] {
            play(song, in: &crossing, at: date)
        }
        #expect(crossing.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.consistency?.streakMonthRange == 0...1)

        var single = ReplayStats()
        play(song, in: &single, times: 1, seconds: 180, at: moment(2026, 5, 1, 12))
        let singleConsistency = try #require(single.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.consistency)
        #expect(singleConsistency.streakMonthRange == nil)
    }

    @Test func hebrewLeapYearHandlesThirteenthMonthDaysAndBingeDaySafely() throws {
        var hebrew = Calendar(identifier: .hebrew)
        hebrew.timeZone = .gmt
        let grid = try #require(ReplayStats.YearGrid(year: 5784, calendar: hebrew))
        #expect(grid.monthStartOffsets.count == 13)
        #expect(grid.daysInYear > 380)

        var stats = ReplayStats()
        let first = track("h1", title: "Tishri Song")
        let thirteenth = track("h13", title: "Elul Song")
        let d1 = try #require(hebrew.date(from: DateComponents(year: 5784, month: 1, day: 10, hour: 12)))
        let d13 = try #require(hebrew.date(from: DateComponents(year: 5784, month: 13, day: 15, hour: 12)))
        let end = try #require(hebrew.date(from: DateComponents(year: 5784, month: 13, day: 29, hour: 12)))
        play(first, in: &stats, times: 2, seconds: 180, at: d1, calendar: hebrew)
        play(thirteenth, in: &stats, times: 5, seconds: 300, at: d13, calendar: hebrew)

        let story = try #require(stats.yearStory(for: 5784, now: end, calendar: hebrew))
        #expect(story.totalPlays == 7)
        #expect(story.totalMinutes == 31)
        #expect(story.months.count == 12)
        #expect(story.monthNarrowNames.count == 12)
        #expect(story.consistency?.activeDays == 2)
        #expect(story.biggestDay?.topTrack?.id == "h13")
        #expect(story.biggestDay?.trackScope == .thatDay)

        // Pruning daily past month 13 still resolves the binge day safely with zero out-of-bounds crash
        let later = try #require(hebrew.date(from: DateComponents(year: 5785, month: 6, day: 15, hour: 12)))
        play(first, in: &stats, times: 1, seconds: 120, at: later, calendar: hebrew)
        let prunedStory = try #require(stats.yearStory(for: 5784, now: later, calendar: hebrew))
        let prunedBinge = try #require(prunedStory.biggestDay)
        #expect(prunedBinge.trackScope == .none)
        #expect(prunedBinge.plays == nil)
    }

    @Test func hebrewCommonYearKeepsElulInTheArcAndActiveDays() throws {
        var hebrew = Calendar(identifier: .hebrew)
        hebrew.timeZone = .gmt
        // 5785 is a common year, yet Foundation still numbers Elul as month thirteen
        let grid = try #require(ReplayStats.YearGrid(year: 5785, calendar: hebrew))
        #expect(grid.daysInYear < 360)
        let tishri = try #require(hebrew.date(from: DateComponents(year: 5785, month: 1, day: 10, hour: 12)))
        let elul = try #require(hebrew.date(from: DateComponents(year: 5785, month: 13, day: 15, hour: 12)))
        let end = try #require(hebrew.date(from: DateComponents(year: 5785, month: 13, day: 29, hour: 12)))
        try #require(hebrew.component(.year, from: elul) == 5785 && hebrew.component(.month, from: elul) == 13)

        var stats = ReplayStats()
        play(track("t", title: "Tishri Song"), in: &stats, times: 2, seconds: 180, at: tishri, calendar: hebrew)
        play(track("e", title: "Elul Song"), in: &stats, times: 5, seconds: 300, at: elul, calendar: hebrew)

        let story = try #require(stats.yearStory(for: 5785, now: end, calendar: hebrew))
        #expect(story.totalPlays == 7)
        #expect(story.months.reduce(0) { $0 + $1.plays } == 7, "Elul's plays belong in the monthly arc")
        #expect(story.months.contains { $0.topTrack?.id == "e" })
        #expect(story.consistency?.activeDays == 2)
        #expect(story.biggestDay?.topTrack?.id == "e")
    }

    @Test func erasIsolatedIslandsPhaseKindsAndBusiestMonthEdges() throws {
        // Six isolated active months separated by silent months keep the four strongest in chronological order
        var islands = ReplayStats()
        let islandMinutes: [(Int, Int)] = [(1, 10), (3, 50), (5, 20), (7, 40), (9, 30), (11, 60)]
        for (month, mins) in islandMinutes {
            let song = track("i\(month)", artists: [ArtistRef(id: "UCi\(month)", name: "Island \(month)")])
            play(song, in: &islands, times: 1, seconds: Double(mins * 60), at: moment(2026, month, 10, 12))
        }
        let islandStory = try #require(islands.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        #expect(islandStory.eras.map(\.startMonth) == [3, 7, 9, 11])

        // Coalesced non-anchored pairs exercise peakSeason, heavyRotation, exploration and chillPhase
        var phases = ReplayStats()
        let phaseMonths: [(Int, Int)] = [
            (1, 100), (2, 100),
            (4, 60), (5, 60),
            (7, 35), (8, 35),
            (10, 10), (11, 10),
        ]
        for (month, mins) in phaseMonths {
            let song = track("ph\(month)", artists: [ArtistRef(id: "UCp\(month)", name: "Phase \(month)")])
            play(song, in: &phases, times: 1, seconds: Double(mins * 60), at: moment(2026, month, 10, 12))
        }
        let phaseStory = try #require(phases.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        #expect(phaseStory.eras.map(\.kind) == [.peakSeason, .heavyRotation, .exploration, .chillPhase])

        // Busiest month tie-break favours more plays then the earliest month
        var tieMonths = ReplayStats()
        let song = track("tm")
        play(song, in: &tieMonths, times: 2, seconds: 300, at: moment(2026, 2, 5, 12))
        play(song, in: &tieMonths, times: 5, seconds: 120, at: moment(2026, 4, 5, 12))
        play(song, in: &tieMonths, times: 5, seconds: 120, at: moment(2026, 6, 5, 12))
        let tieStory = try #require(tieMonths.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        #expect(tieStory.busiestMonthIndex == 3, "April beats February on plays and June on earliness")

        // Zero-second year omits totals and monthlyArc and produces an empty monthly manifest
        var zeroSec = ReplayStats()
        play(track("z1", thumbnail: "https://lh3.googleusercontent.com/z=w120-h120-l80-rj"), in: &zeroSec, times: 3, seconds: 0, at: moment(2026, 5, 1, 12))
        let zeroStory = try #require(zeroSec.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        #expect(zeroStory.busiestMonthIndex == nil)
        #expect(zeroStory.artworks(for: .monthlyArc).isEmpty)
        #expect(!zeroStory.availableSlides.contains(.monthlyArc))
        #expect(!zeroStory.availableSlides.contains(.totals))
    }

    @Test func dailySecondsMismatchAndPartDetailedHoursFallBackCleanly() throws {
        // Daily seconds disagreeing with month.days drops exact-day claims on both bingeDay and openingTrack
        let dayKey = try #require(ReplayStats.dayNumber(year: 2026, month: 3, day: 1, calendar: calendar))
        let mismatchJSON = """
        {
            "months": [
                {
                    "key": {"year": 2026, "month": 3},
                    "songs": {"s1": {"plays": 5, "seconds": 900}},
                    "total": {"plays": 5, "seconds": 900},
                    "days": [600, 300]
                }
            ],
            "daily": [
                {
                    "key": \(dayKey),
                    "songs": {"s1": {"plays": 2, "seconds": 300}},
                    "total": {"plays": 2, "seconds": 300}
                }
            ],
            "tracks": {
                "s1": {"title": "Fallback Song"}
            }
        }
        """
        let mismatchStats = try JSONDecoder().decode(ReplayStats.self, from: Data(mismatchJSON.utf8))
        let mismatchStory = try #require(mismatchStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        #expect(mismatchStory.biggestDay?.trackScope == .thatMonth)
        #expect(mismatchStory.biggestDay?.plays == nil)
        #expect(mismatchStory.openingTrack?.precision == .firstActiveDayMonthTop)

        // Part-detailed year with hours only on December keeps rhythm nil so one month isn't presented as the whole year
        let partialHoursJSON = """
        {
            "months": [
                {
                    "key": {"year": 2026, "month": 12},
                    "songs": {"s1": {"plays": 4, "seconds": 600}},
                    "total": {"plays": 4, "seconds": 600},
                    "days": [600],
                    "hours": [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 600]
                },
                {
                    "key": {"year": 2026, "month": 1},
                    "songs": {"s1": {"plays": 4, "seconds": 600}},
                    "total": {"plays": 4, "seconds": 600}
                }
            ],
            "tracks": {
                "s1": {"title": "Partial Song"}
            }
        }
        """
        let partialStats = try JSONDecoder().decode(ReplayStats.self, from: Data(partialHoursJSON.utf8))
        let partialStory = try #require(partialStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar))
        #expect(partialStory.rhythm == nil)
        #expect(!partialStory.availableSlides.contains(.rhythm))
    }
}
