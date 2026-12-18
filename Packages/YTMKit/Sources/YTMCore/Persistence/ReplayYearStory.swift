import Foundation

/// Ordered slides in a year's Replay story, filtered by what the user's real history supports
public enum ReplayStorySlide: CaseIterable, Hashable, Sendable {
    case cover
    case totals
    case firstPlay
    case topSongs
    case topArtists
    case topAlbums
    case monthlyArc
    case biggestDay
    case rhythm
    case consistency
    case persona
    case finale
}

/// Precomputed analytics for one year's Replay story so the UI renders with zero main-actor aggregation
public struct ReplayYearStory: Equatable, Sendable {
    public struct ArtworkRequest: Equatable, Hashable, Sendable {
        public let url: String
        public let canonicalKey: String
        /// Matches `ImagePipeline.smallEdge` or `ImagePipeline.cardEdge`
        public let pixelEdge: Int
    }

    public struct RankedTrack: Equatable, Hashable, Sendable, Identifiable {
        public let id: String
        public let track: Track
        public let plays: Int
        public let minutes: Int
        /// Normalised and resized to card edge when available
        public let thumbnail: String?
    }

    public struct RankedArtist: Equatable, Hashable, Sendable, Identifiable {
        /// Lowercased name, as artists are grouped by name
        public let id: String
        let channelId: String?
        public let name: String
        public let plays: Int
        public let minutes: Int
        /// Artist portrait when cached, else top track art in the year
        public let thumbnail: String?
    }

    public struct RankedAlbum: Equatable, Hashable, Sendable, Identifiable {
        public let id: String
        public let name: String
        public let artistName: String
        public let plays: Int
        public let minutes: Int
        public let uniqueSongs: Int
        /// Deterministic art from this album's top track in the year
        public let thumbnail: String?
    }

    public struct OpeningTrack: Equatable, Sendable {
        public enum Precision: Equatable, Hashable, Sendable {
            /// Exact first active day in `month.days` and `daily` holds that day with only one song
            case exactDaySingleTrack
            /// Exact first active day in `month.days` and `daily` holds multiple songs
            case exactDayTopTrack
            /// Exact first active day in `month.days`, with pruned `daily` falling back to that month's top song
            case firstActiveDayMonthTop
            /// The earliest active month lacks full day detail, so its top song stands in
            case firstActiveMonthTop
        }

        public let track: Track
        /// Nil only for `.firstActiveMonthTop`
        public let date: Date?
        /// Month index from one for January to twelve for December
        public let month: Int
        public let thumbnail: String?
        public let precision: Precision
    }

    public struct YearOverYear: Equatable, Sendable {
        /// Fractional delta from `ReplayStats.change`, where 0.24 means twenty-four percent more
        public let change: Double
    }

    public struct MonthArc: Equatable, Sendable {
        /// Month index from one for January to twelve for December
        let month: Int
        public let minutes: Int
        let plays: Int
        public let topTrack: RankedTrack?
        let dominantArtist: String?
        let dominantArtistKey: String?
    }

    public struct ListeningEra: Equatable, Sendable, Identifiable {
        public enum Kind: Equatable, Hashable, Sendable {
            case artist(String)
            case peakSeason
            case heavyRotation
            case exploration
            case chillPhase
        }

        /// Zero to three, also serves as the chapter palette slot index
        public let id: Int
        /// Inclusive start month from one to twelve
        public let startMonth: Int
        /// Inclusive end month from one to twelve
        public let endMonth: Int
        public let kind: Kind
    }

    public struct BingeDay: Equatable, Sendable {
        public enum TrackScope: Equatable, Hashable, Sendable {
            /// Exact `daily` record matched `month.days` seconds
            case thatDay
            /// Day pruned from `daily`, showing that month's top song cleanly labelled
            case thatMonth
            case none
        }

        public let date: Date
        public let minutes: Int
        /// Non-nil only when `daily` holds verified whole-day detail
        public let plays: Int?
        public let topTrack: RankedTrack?
        public let trackScope: TrackScope
    }

    public struct Consistency: Equatable, Sendable {
        public let activeDays: Int
        /// Days of the year so far, the whole year once it's over, so a year in progress isn't judged on days to come
        public let elapsedDays: Int
        /// Longest consecutive active days within the year
        public let longestStreak: Int
        /// Preformatted standalone weekday name
        public let bestWeekdayName: String
        /// One normalised intensity per week from zero to one, built from daily seconds so views do zero aggregation
        public let weeklyIntensity: [Double]
        /// Inclusive week range covered by the longest streak, nil when the streak is under two days
        public let streakWeekRange: ClosedRange<Int>?
        /// Inclusive month slots the longest streak's real dates fall in, nil alongside `streakWeekRange`
        public let streakMonthRange: ClosedRange<Int>?
    }

    public struct ListeningRhythm: Equatable, Sendable {
        public enum Daypart: Hashable, Sendable {
            /// Midnight to six in the morning
            case lateNight
            /// Six in the morning to noon
            case morning
            /// Noon to six in the evening
            case afternoon
            /// Six in the evening to midnight
            case evening
        }

        public struct DaypartShares: Equatable, Sendable {
            public let lateNight: Double
            public let morning: Double
            public let afternoon: Double
            public let evening: Double
        }

        /// Length 24, normalised from raw seconds for smooth curves and radial spokes
        public let normalisedHours: [Double]
        /// Zero to twenty-three, taking the first of any tie
        public let peakHour: Int
        public let dominantDaypart: Daypart
        public let daypartShares: DaypartShares
        /// Share of listening from ten at night to four in the morning for night owl scoring
        let lateNightPersonaShare: Double
    }

    public enum PersonaKind: Int, CaseIterable, Hashable, Sendable {
        case nightOwl
        case earlyBird
        case obsessiveLooper
        case streakKeeper
        case deepDiver
        case albumDevotee
        case marathonListener
        case explorer
        case loyalist
    }

    /// Strongly-typed metrics so the app localises every proof line cleanly across all languages
    public enum PersonaEvidence: Equatable, Hashable, Sendable {
        case lateNightShare(percent: Int, peakHour: Int)
        case morningShare(percent: Int, peakHour: Int)
        case topSongReplay(title: String, plays: Int, sharePercent: Int)
        case longestStreak(days: Int, activeDays: Int)
        case artistDepth(artist: String, songs: Int, plays: Int)
        case topAlbumShare(album: String, plays: Int, sharePercent: Int)
        case dailyAverage(minutesPerActiveDay: Int, bingeMinutes: Int)
        case variety(uniqueSongs: Int, uniqueArtists: Int)
        case topArtistDominance(artist: String, sharePercent: Int, eraMonths: Int)
    }

    public struct ListenerPersona: Equatable, Sendable {
        public struct Trait: Equatable, Hashable, Sendable {
            public let kind: PersonaKind
            let score: Double
            public let evidence: PersonaEvidence
        }

        public let primary: Trait
        /// Up to two non-conflicting secondary traits with a score of at least 0.25
        public let secondary: [Trait]
    }

    public let year: Int
    public let totalMinutes: Int
    public let roundedHours: Int
    public let totalDays: Double
    public let totalPlays: Int
    public let uniqueSongs: Int
    public let uniqueArtists: Int
    public let yearOverYear: YearOverYear?

    public let collageThumbnails: [String]
    public let finaleThumbnails: [String]

    public let openingTrack: OpeningTrack?
    /// Always twelve entries from January to December
    public let months: [MonthArc]
    public let busiestMonthIndex: Int?
    public let monthWideNames: [String]
    public let monthShortNames: [String]
    public let monthNarrowNames: [String]
    /// Up to four non-overlapping contiguous active-month chapters
    public let eras: [ListeningEra]

    public let topSongs: [RankedTrack]
    public private(set) var topArtists: [RankedArtist]
    public let topAlbums: [RankedAlbum]

    /// Nil, like `consistency`, when any month this year lacks full day detail
    public let biggestDay: BingeDay?
    public let consistency: Consistency?
    public let rhythm: ListeningRhythm?
    public let persona: ListenerPersona?

    /// Ordered slides with genuine data for this year
    public let availableSlides: [ReplayStorySlide]

    /// Returns a copy with updated artist portraits, nil when nothing changed
    public func applyingArtistThumbnails(_ lookup: (String) -> String?) -> ReplayYearStory? {
        var copy = self
        var changed = false
        for index in copy.topArtists.indices {
            let artist = copy.topArtists[index]
            guard let channelId = artist.channelId, let url = lookup(channelId), artist.thumbnail != url else { continue }
            copy.topArtists[index] = RankedArtist(
                id: artist.id, channelId: channelId, name: artist.name,
                plays: artist.plays, minutes: artist.minutes, thumbnail: url
            )
            changed = true
        }
        return changed ? copy : nil
    }

    /// Canonical-deduped artwork needed for `slide` at the edge each slot asks for, keeping first-seen order
    public func artworks(for slide: ReplayStorySlide) -> [ArtworkRequest] {
        switch slide {
        case .cover:
            Self.dedupedArtworks(collageThumbnails, first: ImagePipeline.cardEdge, rest: ImagePipeline.cardEdge)
        case .firstPlay:
            Self.singleArtwork(openingTrack?.thumbnail)
        case .monthlyArc:
            monthlyArcArtworks()
        case .topSongs:
            Self.rankedArtworks(topSongs.lazy.map(\.thumbnail))
        case .topArtists:
            Self.rankedArtworks(topArtists.lazy.map(\.thumbnail))
        case .topAlbums:
            Self.rankedArtworks(topAlbums.lazy.map(\.thumbnail))
        case .biggestDay:
            Self.singleArtwork(biggestDay?.topTrack?.thumbnail)
        case .finale:
            Self.dedupedArtworks(finaleThumbnails, first: ImagePipeline.cardEdge, rest: ImagePipeline.smallEdge)
        case .totals, .rhythm, .consistency, .persona:
            []
        }
    }

    private func monthlyArcArtworks() -> [ArtworkRequest] {
        var urls: [String] = []
        urls.reserveCapacity(months.count)
        // Put the peak month first, then add the other active months in calendar order, all at small edge for the mini crests
        if let busiestMonthIndex, months.indices.contains(busiestMonthIndex), let peak = months[busiestMonthIndex].topTrack?.thumbnail {
            urls.append(peak)
        }
        for (index, month) in months.enumerated() where index != busiestMonthIndex && month.minutes > 0 {
            if let url = month.topTrack?.thumbnail { urls.append(url) }
        }
        return Self.dedupedArtworks(urls, first: ImagePipeline.smallEdge, rest: ImagePipeline.smallEdge)
    }

    private static func singleArtwork(_ url: String?) -> [ArtworkRequest] {
        guard let url else { return [] }
        return [ArtworkRequest(url: url, canonicalKey: Thumbnail.canonicalKey(url), pixelEdge: ImagePipeline.cardEdge)]
    }

    private static func rankedArtworks(_ thumbnails: some Collection<String?>) -> [ArtworkRequest] {
        // Hero sleeves cap at cardEdge so Replay avoids oversized 1080px downloads, a missing hero leaves all small
        let first = (thumbnails.first ?? nil) == nil ? ImagePipeline.smallEdge : ImagePipeline.cardEdge
        return dedupedArtworks(thumbnails.lazy.compactMap { $0 }, first: first, rest: ImagePipeline.smallEdge)
    }

    /// The first kept cover loads at `first` and the rest at `rest`, so a later size variant never outranks it
    private static func dedupedArtworks(_ urls: some Sequence<String>, first: Int, rest: Int) -> [ArtworkRequest] {
        var result: [ArtworkRequest] = []
        result.reserveCapacity(urls.underestimatedCount)
        var seen: Set<String> = []
        var edge = first
        ReplayStats.uniqueCovers(urls, seen: &seen, into: &result) { url, key in
            defer { edge = rest }
            return ArtworkRequest(url: url, canonicalKey: key, pixelEdge: edge)
        }
        return result
    }
}
