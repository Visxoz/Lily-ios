extension ReplayStats {
    struct PersonaInput {
        let totalPlays: Int
        let totalMinutes: Int
        let uniqueSongs: Int
        let uniqueArtists: Int
        let topSongs: [ReplayYearStory.RankedTrack]
        let topArtists: [ReplayYearStory.RankedArtist]
        let topAlbums: [ReplayYearStory.RankedAlbum]
        let artistAccumulators: [String: ArtistAccumulator]
        let monthArcs: [ReplayYearStory.MonthArc]
        let activeMonthsCount: Int
        let biggestDay: ReplayYearStory.BingeDay?
        let consistency: ReplayYearStory.Consistency?
        let rhythm: ReplayYearStory.ListeningRhythm?
        let hourSeconds: [Int]
    }

    /// Ten at night to four in the morning, the night owl window
    private static let nightOwlHours = [22, 23, 0, 1, 2, 3]

    /// Shares come from the hour buckets alone, so months from before hours were kept don't dilute them
    static func buildRhythm(hourSeconds: [Int]) -> ReplayYearStory.ListeningRhythm? {
        let totalSeconds = hourSeconds.reduce(0, +)
        guard totalSeconds > 0 else { return nil }

        let maxSeconds = hourSeconds.max() ?? 1
        let normalisedHours = hourSeconds.map { Double($0) / Double(maxSeconds) }

        let lateNightSec = (0..<6).reduce(0) { $0 + hourSeconds[$1] }
        let morningSec = (6..<12).reduce(0) { $0 + hourSeconds[$1] }
        let afternoonSec = (12..<18).reduce(0) { $0 + hourSeconds[$1] }
        let eveningSec = (18..<24).reduce(0) { $0 + hourSeconds[$1] }
        let total = Double(totalSeconds)

        let shares = ReplayYearStory.ListeningRhythm.DaypartShares(
            lateNight: Double(lateNightSec) / total,
            morning: Double(morningSec) / total,
            afternoon: Double(afternoonSec) / total,
            evening: Double(eveningSec) / total
        )

        let dayparts: [(ReplayYearStory.ListeningRhythm.Daypart, Int)] = [
            (.lateNight, lateNightSec),
            (.morning, morningSec),
            (.afternoon, afternoonSec),
            (.evening, eveningSec),
        ]
        var dominantDaypart: ReplayYearStory.ListeningRhythm.Daypart = .lateNight
        var bestDaypartSeconds = -1
        for (part, seconds) in dayparts where seconds > bestDaypartSeconds {
            bestDaypartSeconds = seconds
            dominantDaypart = part
        }

        let nightOwlSeconds = nightOwlHours.reduce(0) { $0 + hourSeconds[$1] }

        return ReplayYearStory.ListeningRhythm(
            normalisedHours: normalisedHours,
            peakHour: peakHour(in: 0..<24, hourSeconds: hourSeconds),
            dominantDaypart: dominantDaypart,
            daypartShares: shares,
            lateNightPersonaShare: Double(nightOwlSeconds) / total
        )
    }

    static func buildPersona(_ input: PersonaInput) -> ReplayYearStory.ListenerPersona? {
        // Honesty floor, avoid labelling a listener on a handful of stray plays
        guard input.totalPlays >= 5 || input.totalMinutes >= 10 else { return nil }

        var candidates: [ReplayYearStory.ListenerPersona.Trait] = []

        if let rhythm = input.rhythm {
            if rhythm.lateNightPersonaShare >= 0.25 {
                let score = ramp(rhythm.lateNightPersonaShare, low: 0.22, high: 0.58)
                let nightPeak = peakHour(in: nightOwlHours, hourSeconds: input.hourSeconds)
                candidates.append(
                    ReplayYearStory.ListenerPersona.Trait(
                        kind: .nightOwl,
                        score: score,
                        evidence: .lateNightShare(
                            percent: percent(rhythm.lateNightPersonaShare),
                            peakHour: nightPeak
                        )
                    )
                )
            }
            if rhythm.daypartShares.morning >= 0.25 {
                let score = ramp(rhythm.daypartShares.morning, low: 0.22, high: 0.58)
                let morningPeak = peakHour(in: 6..<12, hourSeconds: input.hourSeconds)
                candidates.append(
                    ReplayYearStory.ListenerPersona.Trait(
                        kind: .earlyBird,
                        score: score,
                        evidence: .morningShare(
                            percent: percent(rhythm.daypartShares.morning),
                            peakHour: morningPeak
                        )
                    )
                )
            }
        }

        if let topSong = input.topSongs.first, input.totalPlays > 0, topSong.plays >= 3 {
            let share = min(1.0, Double(topSong.plays) / Double(input.totalPlays))
            if share >= 0.12 || topSong.plays >= 10 {
                let score = 0.65 * ramp(share, low: 0.05, high: 0.28) + 0.35 * ramp(Double(topSong.plays), low: 3, high: 60)
                if score > 0 {
                    candidates.append(
                        ReplayYearStory.ListenerPersona.Trait(
                            kind: .obsessiveLooper,
                            score: score,
                            evidence: .topSongReplay(
                                title: topSong.track.title,
                                plays: topSong.plays,
                                sharePercent: percent(share)
                            )
                        )
                    )
                }
            }
        }

        if let consistency = input.consistency, consistency.longestStreak >= 3 {
            let activeRatio = Double(consistency.activeDays) / Double(max(1, consistency.elapsedDays))
            let score = 0.60 * ramp(Double(consistency.longestStreak), low: 2, high: 30)
                + 0.40 * ramp(activeRatio, low: 0.15, high: 0.80)
            if score > 0 {
                candidates.append(
                    ReplayYearStory.ListenerPersona.Trait(
                        kind: .streakKeeper,
                        score: score,
                        evidence: .longestStreak(days: consistency.longestStreak, activeDays: consistency.activeDays)
                    )
                )
            }
        }

        if let deepest = deepestArtist(in: input.artistAccumulators), deepest.uniqueSongs >= 5, deepest.tally.plays >= 10 {
            let score = 0.70 * ramp(Double(deepest.uniqueSongs), low: 4, high: 28)
                + 0.30 * ramp(Double(deepest.tally.plays), low: 10, high: 120)
            if score > 0 {
                candidates.append(
                    ReplayYearStory.ListenerPersona.Trait(
                        kind: .deepDiver,
                        score: score,
                        evidence: .artistDepth(artist: deepest.name, songs: deepest.uniqueSongs, plays: deepest.tally.plays)
                    )
                )
            }
        }

        if let topAlbum = input.topAlbums.first, topAlbum.plays >= 5, topAlbum.uniqueSongs >= 3, input.totalPlays > 0 {
            let share = min(1.0, Double(topAlbum.plays) / Double(input.totalPlays))
            let score = 0.65 * ramp(share, low: 0.08, high: 0.40)
                + 0.35 * ramp(Double(topAlbum.uniqueSongs), low: 2, high: 12)
            if score > 0 {
                candidates.append(
                    ReplayYearStory.ListenerPersona.Trait(
                        kind: .albumDevotee,
                        score: score,
                        evidence: .topAlbumShare(
                            album: topAlbum.name,
                            plays: topAlbum.plays,
                            sharePercent: percent(share)
                        )
                    )
                )
            }
        }

        // Both are nil unless every month has full day detail, so the whole year's minutes match its active days
        if let consistency = input.consistency, let binge = input.biggestDay, consistency.activeDays >= 1 {
            let dailyAverage = Int((Double(input.totalMinutes) / Double(consistency.activeDays)).rounded())
            if dailyAverage >= 45 || binge.minutes >= 180 {
                let score = 0.60 * ramp(Double(dailyAverage), low: 30, high: 150)
                    + 0.40 * ramp(Double(binge.minutes), low: 120, high: 480)
                if score > 0 {
                    candidates.append(
                        ReplayYearStory.ListenerPersona.Trait(
                            kind: .marathonListener,
                            score: score,
                            evidence: .dailyAverage(minutesPerActiveDay: dailyAverage, bingeMinutes: binge.minutes)
                        )
                    )
                }
            }
        }

        if input.uniqueSongs >= 5, input.totalPlays > 0 {
            let noveltyRatio = Double(input.uniqueSongs) / Double(input.totalPlays)
            let songBreadth = ramp(Double(input.uniqueSongs), low: 4, high: 100)
            let artistBreadth = input.uniqueArtists > 0 ? ramp(Double(input.uniqueArtists), low: 2, high: 40) : 0
            // Gated on novelty, as a big library played on repeat is breadth without exploring
            let score = ramp(noveltyRatio, low: 0.25, high: 0.85) * (0.50 + 0.25 * songBreadth + 0.25 * artistBreadth)
            if score > 0 {
                candidates.append(
                    ReplayYearStory.ListenerPersona.Trait(
                        kind: .explorer,
                        score: score,
                        evidence: .variety(uniqueSongs: input.uniqueSongs, uniqueArtists: input.uniqueArtists)
                    )
                )
            }
        }

        if let topArtist = input.topArtists.first, input.totalPlays > 0 {
            let share = min(1.0, Double(topArtist.plays) / Double(input.totalPlays))
            let eraMonths = input.monthArcs.count { $0.dominantArtistKey == topArtist.id }
            if share >= 0.15 || eraMonths >= 2 {
                let monthRatio = Double(eraMonths) / Double(max(1, input.activeMonthsCount))
                let score = 0.65 * ramp(share, low: 0.12, high: 0.55) + 0.35 * ramp(monthRatio, low: 0.20, high: 0.80)
                if score > 0 {
                    candidates.append(
                        ReplayYearStory.ListenerPersona.Trait(
                            kind: .loyalist,
                            score: score,
                            evidence: .topArtistDominance(
                                artist: topArtist.name,
                                sharePercent: percent(share),
                                eraMonths: eraMonths
                            )
                        )
                    )
                }
            }
        }

        // Sparse legacy years above the floor still deserve an honest trait when songs exist
        if candidates.isEmpty, input.uniqueSongs > 0 {
            let novelty = input.totalPlays > 0 ? Double(input.uniqueSongs) / Double(input.totalPlays) : 0.5
            candidates.append(
                ReplayYearStory.ListenerPersona.Trait(
                    kind: .explorer,
                    score: max(0.1, min(1.0, novelty)),
                    evidence: .variety(uniqueSongs: input.uniqueSongs, uniqueArtists: input.uniqueArtists)
                )
            )
        }

        guard !candidates.isEmpty else { return nil }

        let ranked = candidates.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.kind.rawValue < b.kind.rawValue
        }

        let primary = ranked[0]
        var secondary: [ReplayYearStory.ListenerPersona.Trait] = []
        for candidate in ranked.dropFirst() where candidate.score >= 0.25 {
            guard !personasConflict(primary.kind, candidate.kind),
                  !secondary.contains(where: { personasConflict($0.kind, candidate.kind) })
            else { continue }
            secondary.append(candidate)
            if secondary.count == 2 { break }
        }

        return ReplayYearStory.ListenerPersona(primary: primary, secondary: secondary)
    }

    private static func deepestArtist(in accumulators: [String: ArtistAccumulator]) -> ArtistAccumulator? {
        var best: ArtistAccumulator?
        for acc in accumulators.values {
            if let current = best {
                if acc.uniqueSongs < current.uniqueSongs { continue }
                if acc.uniqueSongs == current.uniqueSongs {
                    if acc.tally < current.tally { continue }
                    if acc.tally == current.tally, acc.name >= current.name { continue }
                }
            }
            best = acc
        }
        return best
    }

    /// First of any tie, in the order `hours` lists them
    static func peakHour(in hours: some Collection<Int>, hourSeconds: [Int]) -> Int {
        var bestHour = hours.first ?? 0
        var bestSeconds = -1
        for hour in hours where hourSeconds[hour] > bestSeconds {
            bestSeconds = hourSeconds[hour]
            bestHour = hour
        }
        return bestHour
    }

    private static func personasConflict(_ a: ReplayYearStory.PersonaKind, _ b: ReplayYearStory.PersonaKind) -> Bool {
        switch (a, b) {
        case (.nightOwl, .earlyBird),
             (.earlyBird, .nightOwl),
             (.explorer, .obsessiveLooper),
             (.obsessiveLooper, .explorer),
             (.explorer, .loyalist),
             (.loyalist, .explorer):
            true
        default:
            false
        }
    }

    /// Whole percent, never zero so a trait's proof line never reads 0%
    private static func percent(_ share: Double) -> Int {
        max(1, Int((share * 100).rounded()))
    }

    private static func ramp(_ value: Double, low: Double, high: Double) -> Double {
        guard high > low else { return value >= high ? 1.0 : 0.0 }
        return min(1.0, max(0.0, (value - low) / (high - low)))
    }
}
