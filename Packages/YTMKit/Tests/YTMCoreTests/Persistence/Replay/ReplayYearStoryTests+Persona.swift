import Foundation
import Testing
@testable import YTMCore

extension ReplayYearStoryTests {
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

    @Test func personaConflictsFilterPrimaryAndSecondaryTraits() throws {
        // Both nightOwl and earlyBird qualify, so the runner-up conflicts with primary and is dropped
        let rows: [(lead: Int, other: Int, kind: ReplayYearStory.PersonaKind, rival: ReplayYearStory.PersonaKind)] = [
            (23, 8, .nightOwl, .earlyBird),
            (8, 23, .earlyBird, .nightOwl),
        ]
        for (lead, other, kind, rival) in rows {
            var stats = ReplayStats()
            for idx in 1...4 {
                let song = track("s\(idx)")
                play(song, in: &stats, times: idx <= 3 ? 3 : 2, seconds: 180, at: moment(2026, 5, 1, lead))
                play(song, in: &stats, times: idx <= 3 ? 2 : 3, seconds: 180, at: moment(2026, 5, 1, other))
            }
            let persona = try #require(stats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
            #expect(persona.primary.kind == kind)
            #expect(!persona.secondary.contains { $0.kind == rival })
        }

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
        // The afternoon is the busiest hour overall, but the night owl's peak only looks at the night
        var nightStats = ReplayStats()
        play(track("n1"), in: &nightStats, times: 3, seconds: 10, at: moment(2026, 5, 1, 23))
        play(track("n2"), in: &nightStats, times: 4, seconds: 10, at: moment(2026, 5, 1, 1))
        play(track("n3"), in: &nightStats, times: 5, seconds: 10, at: moment(2026, 5, 1, 14))
        let night = try #require(nightStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(night.primary.kind == .nightOwl)
        #expect(night.primary.evidence == .lateNightShare(percent: 58, peakHour: 1))

        var earlyStats = ReplayStats()
        play(track("e1"), in: &earlyStats, times: 5, seconds: 10, at: moment(2026, 5, 1, 8))
        play(track("e2"), in: &earlyStats, times: 5, seconds: 10, at: moment(2026, 5, 1, 8))
        let early = try #require(earlyStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(early.primary.kind == .earlyBird)
        #expect(early.primary.evidence == .morningShare(percent: 100, peakHour: 8))

        var loopStats = ReplayStats()
        play(track("loop", title: "Loop Hit"), in: &loopStats, times: 40, seconds: 10, at: moment(2026, 5, 1, 14))
        let looper = try #require(loopStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(looper.primary.kind == .obsessiveLooper)
        #expect(looper.primary.evidence == .topSongReplay(title: "Loop Hit", plays: 40, sharePercent: 100))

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

        var albumStats = ReplayStats()
        let lp = AlbumRef(id: "lp1", name: "Masterwork")
        for idx in 1...12 {
            let artist = ArtistRef(id: "UC\(idx % 4)", name: "Band \(idx % 4)")
            play(track("lp\(idx)", artists: [artist], album: lp), in: &albumStats, times: 1, seconds: 10, at: moment(2026, 5, 1, 14))
        }
        let devotee = try #require(albumStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(devotee.primary.kind == .albumDevotee)
        #expect(devotee.primary.evidence == .topAlbumShare(album: "Masterwork", plays: 12, sharePercent: 100))

        var marathonStats = ReplayStats()
        for idx in 1...4 {
            play(track("ma\(idx)"), in: &marathonStats, times: 1, seconds: 3_000, at: moment(2026, 5, 1, 14))
            play(track("ma\(idx)"), in: &marathonStats, times: 1, seconds: 7_500, at: moment(2026, 5, 2, 14))
        }
        let marathon = try #require(marathonStats.yearStory(for: 2026, now: moment(2026, 12, 31), calendar: calendar)?.persona)
        #expect(marathon.primary.kind == .marathonListener)
        #expect(marathon.primary.evidence == .dailyAverage(minutesPerActiveDay: 350, bingeMinutes: 500))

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
}
