import Foundation

extension ReplayStats {
    /// Exact recorded listening seconds across all months in `year`
    public func totalSeconds(for year: Int) -> Int {
        months.reduce(0) { $1.key.year == year ? $0 + $1.total.seconds : $0 }
    }

    /// Nil when nothing was played or heard in `year`, pass a precomputed `yearOverYear` value when already calculated to skip a second scan
    public func yearStory(
        for year: Int,
        now: Date,
        calendar: Calendar,
        yearOverYear precomputedYearOverYear: Double?? = nil
    ) -> ReplayYearStory? {
        var yearMonthIndices: [Int] = []
        yearMonthIndices.reserveCapacity(12)
        var estimatedSongs = 0
        for (index, month) in months.enumerated() where month.key.year == year {
            yearMonthIndices.append(index)
            estimatedSongs += month.songs.count
        }
        guard !yearMonthIndices.isEmpty, let grid = YearGrid(year: year, calendar: calendar) else { return nil }

        struct YearSongEntry {
            var tally: Tally
            let song: Song
            let artists: SongArtists
        }

        // One pass over this year's months gathers totals, month leaders and year songs without re-scanning
        var yearTotal = Tally()
        var yearSongs: [String: YearSongEntry] = [:]
        yearSongs.reserveCapacity(min(estimatedSongs, tracks.count))
        var hourSeconds = Array(repeating: 0, count: 24)
        var daySeconds = Array(repeating: 0, count: grid.daysInYear)
        var weekdaySeconds = Array(repeating: 0, count: 7)
        var monthTotals = Array(repeating: Tally(), count: 12)
        var monthTopTracks: [ReplayYearStory.RankedTrack?] = Array(repeating: nil, count: 12)
        var monthDominantArtists: [String?] = Array(repeating: nil, count: 12)
        var monthDominantArtistKeys: [String?] = Array(repeating: nil, count: 12)
        // Day detail began part way through, so earlier months hold only their total
        var wholeDays = true
        var monthHasDays = Array(repeating: true, count: 12)

        for index in yearMonthIndices {
            let month = months[index]
            yearTotal += month.total
            let hasDays = month.hasDayDetail
            if !hasDays { wholeDays = false }
            for (hour, heard) in month.hours.enumerated() where hour < 24 && heard > 0 {
                hourSeconds[hour] += heard
            }
            let monthIndex = grid.slotIndex(forMonth: month.key.month)
            // Thirteen-month leap years like Hebrew still contribute day activity even outside the twelve-month arc
            if let monthIndex, grid.monthStartOffsets.indices.contains(monthIndex) {
                let startOffset = grid.monthStartOffsets[monthIndex]
                let maxDays = grid.monthDayCounts[monthIndex]
                for (dayIndex, heard) in month.days.enumerated() where dayIndex < maxDays && heard > 0 {
                    let doy = startOffset + dayIndex
                    guard doy >= 0, doy < grid.daysInYear else { continue }
                    daySeconds[doy] += heard
                    weekdaySeconds[(grid.jan1WeekdayOffset + doy) % 7] += heard
                }
            }
            guard let monthIndex, (0..<12).contains(monthIndex) else {
                for (id, tally) in month.songs {
                    if let entryIndex = yearSongs.index(forKey: id) {
                        yearSongs.values[entryIndex].tally += tally
                    } else if let found = tracks[id] {
                        yearSongs[id] = YearSongEntry(tally: tally, song: found, artists: Self.uniqueArtists(of: found))
                    }
                }
                continue
            }
            monthTotals[monthIndex] += month.total
            monthHasDays[monthIndex] = hasDays

            // Combine year-song folding with this month's top track and dominant artist in one scan
            var bestSong: Ranked<SongEntry>?
            var monthArtists: [String: MonthArtist] = [:]
            monthArtists.reserveCapacity(min(month.songs.count, 64))
            for (id, tally) in month.songs {
                let song: Song
                let artists: SongArtists
                if let entryIndex = yearSongs.index(forKey: id) {
                    yearSongs.values[entryIndex].tally += tally
                    song = yearSongs.values[entryIndex].song
                    artists = yearSongs.values[entryIndex].artists
                } else {
                    guard let found = tracks[id] else { continue }
                    song = found
                    artists = Self.uniqueArtists(of: found)
                    yearSongs[id] = YearSongEntry(tally: tally, song: found, artists: artists)
                }
                if let current = bestSong {
                    if tally >= current.tally {
                        let entry = SongEntry(id: id, song: song)
                        if tally > current.tally || Self.songComesBefore(entry, current.item) {
                            bestSong = Ranked(item: entry, tally: tally)
                        }
                    }
                } else {
                    bestSong = Ranked(item: SongEntry(id: id, song: song), tally: tally)
                }
                let songRank = SongRank(tally: tally, id: id)
                artists.forEach { key, artist in
                    if let artistIndex = monthArtists.index(forKey: key) {
                        monthArtists.values[artistIndex].add(songRank, name: artist.name)
                    } else {
                        monthArtists[key] = MonthArtist(name: artist.name, tally: tally, bestSong: songRank)
                    }
                }
            }
            var dominantKey: String?
            var dominant: MonthArtist?
            for (key, artist) in monthArtists {
                if let current = dominant,
                   let currentKey = dominantKey,
                   artist.tally < current.tally || (artist.tally == current.tally && key >= currentKey) {
                    continue
                }
                dominantKey = key
                dominant = artist
            }
            monthTopTracks[monthIndex] = bestSong.map(Self.makeRankedTrack)
            monthDominantArtists[monthIndex] = dominant?.name
            monthDominantArtistKeys[monthIndex] = dominantKey
        }

        guard yearTotal.plays > 0 || yearTotal.seconds > 0 else { return nil }

        // Build month arcs and locate the peak month in one small twelve-step loop
        var monthArcs: [ReplayYearStory.MonthArc] = []
        monthArcs.reserveCapacity(12)
        var busiestMonthIndex: Int?
        var busiestMonthSeconds = 0
        var busiestMonthPlays = 0
        var activeMonthsCount = 0

        for monthIndex in 0..<12 {
            let total = monthTotals[monthIndex]
            let minutes = Self.minutes(total.seconds)
            if minutes > 0 { activeMonthsCount += 1 }
            if total.seconds > 0 {
                let beats = total.seconds > busiestMonthSeconds
                    || (total.seconds == busiestMonthSeconds && total.plays > busiestMonthPlays)
                if busiestMonthIndex == nil || beats {
                    busiestMonthIndex = monthIndex
                    busiestMonthSeconds = total.seconds
                    busiestMonthPlays = total.plays
                }
            }
            monthArcs.append(
                ReplayYearStory.MonthArc(
                    month: monthIndex + 1,
                    minutes: minutes,
                    plays: total.plays,
                    topTrack: monthTopTracks[monthIndex],
                    dominantArtist: monthDominantArtists[monthIndex],
                    dominantArtistKey: monthDominantArtistKeys[monthIndex]
                )
            )
        }

        // Artists and albums share one loop over unique songs while top tracks read lazily without a staging array
        var artistAccumulators: [String: ArtistAccumulator] = [:]
        artistAccumulators.reserveCapacity(min(yearSongs.count, 512))
        var albumAccumulators: [String: AlbumAccumulator] = [:]
        albumAccumulators.reserveCapacity(min(yearSongs.count, 512))

        for (id, entry) in yearSongs {
            let song = entry.song
            let tally = entry.tally
            let songRank = SongRank(tally: tally, id: id)
            Self.addArtists(entry.artists, thumbnail: song.thumbnail, rank: songRank, to: &artistAccumulators)

            if let album = song.album {
                let firstArtist = song.artists?.first?.name ?? ""
                if let index = albumAccumulators.index(forKey: album.id) {
                    albumAccumulators.values[index].add(songRank, name: album.name, artistName: firstArtist, thumbnail: song.thumbnail)
                } else {
                    albumAccumulators[album.id] = AlbumAccumulator(
                        id: album.id,
                        name: album.name,
                        artistName: firstArtist,
                        tally: tally,
                        thumbnail: song.thumbnail,
                        bestSong: songRank,
                        bestArtistSong: !firstArtist.isEmpty ? songRank : nil,
                        bestArtSong: song.thumbnail != nil ? songRank : nil
                    )
                }
            }
        }

        let uniqueSongs = yearSongs.count
        let uniqueArtists = artistAccumulators.count

        // Ranked once, as the collage reads down the same order past the top five
        let rankedTopSongs = Self.top(
            yearSongs.lazy.map { Ranked(item: SongEntry(id: $0.key, song: $0.value.song), tally: $0.value.tally) },
            48,
            by: Self.songComesBefore
        )
        let topSongs = rankedTopSongs.prefix(5).map(Self.makeRankedTrack)

        let topArtists = Self.top(
            artistAccumulators.values.lazy.map { Ranked(item: $0, tally: $0.tally) },
            5,
            by: Self.artistComesBefore
        ).map { ranked in
            ReplayYearStory.RankedArtist(
                id: ranked.item.key,
                channelId: ranked.item.channelId,
                name: ranked.item.name,
                plays: ranked.tally.plays,
                minutes: Self.minutes(ranked.tally.seconds),
                thumbnail: ranked.item.channelId.flatMap { artistThumbnails[$0] }
                    ?? ranked.item.thumbnail.map { Thumbnail.resized($0, edge: Thumbnail.card) }
            )
        }

        let topAlbums = Self.top(
            albumAccumulators.values.lazy.map { Ranked(item: $0, tally: $0.tally) },
            5,
            by: Self.albumComesBefore
        ).map { ranked in
            ReplayYearStory.RankedAlbum(
                id: ranked.item.id,
                name: ranked.item.name,
                artistName: ranked.item.artistName,
                plays: ranked.tally.plays,
                minutes: Self.minutes(ranked.tally.seconds),
                uniqueSongs: ranked.item.uniqueSongs,
                thumbnail: ranked.item.thumbnail.map { Thumbnail.resized($0, edge: Thumbnail.card) }
            )
        }

        // Deduped by canonical key so size variants of the same cover don't repeat in the collage or poster
        let collageThumbnails = Self.buildCollageThumbnails(
            topSongs: rankedTopSongs,
            albums: albumAccumulators.values
        )
        let finaleThumbnails = Self.buildFinaleThumbnails(
            topSongs: topSongs,
            topAlbums: topAlbums,
            collage: collageThumbnails
        )

        // Streaks, weekly pulse, biggest day and opening day all share one pass over daySeconds
        let dayScan = Self.scanDays(daySeconds)
        // A month holding only its total would skew streaks, the cadence bars and the biggest day
        let consistency = wholeDays
            ? Self.buildConsistency(
                scan: dayScan,
                daySeconds: daySeconds,
                weekdaySeconds: weekdaySeconds,
                grid: grid,
                elapsedDays: grid.elapsedDays(now: now, calendar: calendar)
            )
            : nil
        let biggestDay = wholeDays
            ? buildBingeDay(scan: dayScan, grid: grid, monthArcs: monthArcs, calendar: calendar)
            : nil
        // Without the first month's days the earliest kept day isn't the first play, so its month stands in
        let firstMonth = monthTotals.firstIndex { $0.plays > 0 || $0.seconds > 0 }
        let earliestDoy = (firstMonth.map { monthHasDays[$0] } ?? wholeDays) ? dayScan.earliestActiveDay : nil
        let openingTrack = buildOpeningTrack(
            earliestDoy: earliestDoy,
            daySeconds: daySeconds,
            grid: grid,
            monthArcs: monthArcs,
            calendar: calendar
        )

        let eras = Self.buildEras(
            monthArcs: monthArcs,
            busiestMonthIndex: busiestMonthIndex
        )
        // Hours started with days, so a part-detailed year would pass a few weeks off as the whole year
        let rhythm = wholeDays ? Self.buildRhythm(hourSeconds: hourSeconds) : nil
        let yearOverYearDelta = switch precomputedYearOverYear {
        case .some(let value): value
        case .none: change(of: .year(year), now: now, calendar: calendar)?.change
        }
        let yearOverYear = yearOverYearDelta.map(ReplayYearStory.YearOverYear.init)

        let totalMinutes = Self.minutes(yearTotal.seconds)

        let persona = Self.buildPersona(
            PersonaInput(
                totalPlays: yearTotal.plays,
                totalMinutes: totalMinutes,
                uniqueSongs: uniqueSongs,
                uniqueArtists: uniqueArtists,
                topSongs: topSongs,
                topArtists: topArtists,
                topAlbums: topAlbums,
                artistAccumulators: artistAccumulators,
                monthArcs: monthArcs,
                activeMonthsCount: activeMonthsCount,
                biggestDay: biggestDay,
                consistency: consistency,
                rhythm: rhythm,
                hourSeconds: hourSeconds
            )
        )

        let availableSlides = Self.buildAvailableSlides(
            openingTrack: openingTrack,
            totalMinutes: totalMinutes,
            totalPlays: yearTotal.plays,
            busiestMonthIndex: busiestMonthIndex,
            topSongs: topSongs,
            topArtists: topArtists,
            topAlbums: topAlbums,
            biggestDay: biggestDay,
            rhythm: rhythm,
            consistency: consistency,
            persona: persona
        )

        return ReplayYearStory(
            year: year,
            totalMinutes: totalMinutes,
            roundedHours: Int((Double(yearTotal.seconds) / 3600.0).rounded()),
            totalDays: Double(yearTotal.seconds) / 86400.0,
            totalPlays: yearTotal.plays,
            uniqueSongs: uniqueSongs,
            uniqueArtists: uniqueArtists,
            yearOverYear: yearOverYear,
            collageThumbnails: collageThumbnails,
            finaleThumbnails: finaleThumbnails,
            openingTrack: openingTrack,
            months: monthArcs,
            busiestMonthIndex: busiestMonthIndex,
            monthWideNames: grid.monthWideNames,
            monthShortNames: grid.monthShortNames,
            monthNarrowNames: grid.monthNarrowNames,
            eras: eras,
            topSongs: topSongs,
            topArtists: topArtists,
            topAlbums: topAlbums,
            biggestDay: biggestDay,
            consistency: consistency,
            rhythm: rhythm,
            persona: persona,
            availableSlides: availableSlides
        )
    }

    private static func buildAvailableSlides(
        openingTrack: ReplayYearStory.OpeningTrack?,
        totalMinutes: Int,
        totalPlays: Int,
        busiestMonthIndex: Int?,
        topSongs: [ReplayYearStory.RankedTrack],
        topArtists: [ReplayYearStory.RankedArtist],
        topAlbums: [ReplayYearStory.RankedAlbum],
        biggestDay: ReplayYearStory.BingeDay?,
        rhythm: ReplayYearStory.ListeningRhythm?,
        consistency: ReplayYearStory.Consistency?,
        persona: ReplayYearStory.ListenerPersona?
    ) -> [ReplayStorySlide] {
        var slides: [ReplayStorySlide] = [.cover]
        if totalMinutes > 0, totalPlays > 0 { slides.append(.totals) }
        if openingTrack != nil { slides.append(.firstPlay) }
        if !topSongs.isEmpty { slides.append(.topSongs) }
        if !topArtists.isEmpty { slides.append(.topArtists) }
        if !topAlbums.isEmpty { slides.append(.topAlbums) }
        if busiestMonthIndex != nil { slides.append(.monthlyArc) }
        if biggestDay != nil, (consistency?.activeDays ?? 0) >= 2 { slides.append(.biggestDay) }
        if rhythm != nil { slides.append(.rhythm) }
        if let consistency, consistency.activeDays >= 2 { slides.append(.consistency) }
        if persona != nil { slides.append(.persona) }
        slides.append(.finale)
        return slides
    }
}
