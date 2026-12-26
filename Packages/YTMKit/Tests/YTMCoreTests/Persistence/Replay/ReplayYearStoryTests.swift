import Foundation
import Testing
@testable import YTMCore

struct ReplayYearStoryTests {
    let calendar = gmtCalendar

    func track(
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

    func play(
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
        play(aArt3, in: &stats, times: 3, seconds: 240, at: moment(2026, 12, 10, 0))

        let change = stats.change(of: .year(2026), now: moment(2027, 1, 5), calendar: calendar)?.change
        let story = try #require(stats.yearStory(for: 2026, now: moment(2027, 1, 5), calendar: calendar, yearOverYear: change))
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
        #expect(story.totalMinutes == 289)
        // 2026 heard 17,360s against 2025's 3,600s
        #expect(stats.totalSeconds(for: 2026) == 17_360)
        #expect(stats.totalSeconds(for: 2025) == 3_600)
        #expect(story.yearOverYear == Double(17_360 - 3_600) / 3_600)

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
        #expect(topAlbum.thumbnail == Thumbnail.resized("https://lh3.googleusercontent.com/artA1=w120-h120-l80-rj", edge: Thumbnail.card))

        #expect(story.months.count == 12)
        #expect(story.monthWideNames == Array(calendar.standaloneMonthSymbols.prefix(12)))
        #expect(story.monthShortNames == Array(calendar.shortStandaloneMonthSymbols.prefix(12)))
        #expect(story.monthNarrowNames == Array(calendar.veryShortStandaloneMonthSymbols.prefix(12)))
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

        let rhythm = try #require(story.rhythm)
        #expect(rhythm.normalisedHours.count == 24)
        #expect(rhythm.peakHour == 23)
        #expect(rhythm.normalisedHours[23] == 1.0)
        #expect(rhythm.lateNightPersonaShare == 1.0)

        // Weekly acoustic pulse
        let consistency = try #require(story.consistency)
        #expect(consistency.elapsedDays == 365)
        #expect(consistency.weeklyIntensity.count == 53)
        #expect(consistency.weeklyIntensity.max() == 1.0)
        #expect(consistency.weeklyIntensity.allSatisfy { (0.0...1.0).contains($0) })
        #expect(consistency.longestStreak == 5)

        // Album devotee also clears the floor, but only the top two make it
        let persona = try #require(story.persona)
        #expect(persona.primary.kind == .nightOwl)
        #expect(persona.secondary.map(\.kind) == [.loyalist, .obsessiveLooper])

        // Single-tier artwork manifest uses cardEdge for heroes and smallEdge for supporting tiles, never playerEdge
        let coverArt = story.artworks(for: .cover)
        #expect(!coverArt.isEmpty && coverArt.allSatisfy { $0.pixelEdge == ImagePipeline.cardEdge })
        #expect(story.artworks(for: .firstPlay).first?.pixelEdge == ImagePipeline.cardEdge)
        let monthlyArt = story.artworks(for: .monthlyArc)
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
            ],
            "peak month first followed by distinct active month covers in calendar order"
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
                    },
                    "total": {"plays": 15, "seconds": 3000}
                },
                {
                    "key": {"year": 2026, "month": 2},
                    "songs": {
                        "s1": {"plays": 8, "seconds": 1600}
                    },
                    "total": {"plays": 8, "seconds": 1600}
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
        #expect(story.topArtists.map(\.id) == ["alias one", "alias two"])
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
        // Prior year baseline above the comparison floor
        play(dualDup, in: &stats, times: 1, seconds: 60, at: moment(2024, 12, 20, 14))
        play(dualDup, in: &stats, times: 20, seconds: 180, at: moment(2025, 4, 1, 14))
        // Spread plays across two months so cached song artists reuse lowercased keys across months and the year pass
        play(dualDup, in: &stats, times: 1, seconds: 180, at: moment(2026, 4, 1, 14))
        play(dualDup, in: &stats, times: 1, seconds: 180, at: moment(2026, 5, 1, 14))
        play(trioDup, in: &stats, times: 3, seconds: 180, at: moment(2026, 4, 2, 14))

        let story = try #require(
            stats.yearStory(for: 2026, now: moment(2027, 1, 5), calendar: calendar, yearOverYear: 0.42)
        )
        #expect(story.yearOverYear == 0.42)
        #expect(stats.change(of: .year(2026), now: moment(2027, 1, 5), calendar: calendar)?.change == Double(900 - 3_600) / 3_600)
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
        #expect(
            finaleStory.artworks(for: .finale).map(\.pixelEdge)
                == [ImagePipeline.cardEdge] + Array(repeating: ImagePipeline.smallEdge, count: 4),
            "bento mosaic holds one cardEdge hero and four smallEdge tiles"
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

    @Test func rhythmTiesGoToTheFirst() throws {
        var hours = Array(repeating: 0, count: 24)
        for hour in [1, 9, 20, 23] { hours[hour] = 60 }
        let rhythm = try #require(ReplayStats.buildRhythm(hourSeconds: hours))
        #expect(rhythm.peakHour == 1)
        #expect(rhythm.dominantDaypart == .evening, "two evening hours beat one night and one morning")
        #expect(ReplayStats.peakHour(in: [22, 23, 0, 1], hourSeconds: hours) == 23, "first as listed")
        hours[23] = 0
        #expect(ReplayStats.buildRhythm(hourSeconds: hours)?.dominantDaypart == .lateNight)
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
