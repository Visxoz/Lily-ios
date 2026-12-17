extension ReplayStats {
    struct SongEntry {
        let id: String
        let song: Song
    }

    struct SongRank {
        let tally: Tally
        let id: String

        func beats(_ other: Self) -> Bool {
            tally != other.tally ? tally > other.tally : id < other.id
        }
    }

    /// Lightweight per-month artist tracker, skipping year-level fields like unique songs and art
    struct MonthArtist {
        var name: String
        var tally: Tally
        var bestSong: SongRank

        mutating func add(_ rank: SongRank, name: String) {
            tally += rank.tally
            if rank.beats(bestSong) {
                self.name = name
                bestSong = rank
            }
        }
    }

    /// Keyed by lowercased name, as `artists` groups, so the key doubles as a unique ID
    struct ArtistAccumulator {
        let key: String
        var channelId: String?
        var name: String
        var tally: Tally
        var uniqueSongs = 1
        var thumbnail: String?
        var bestSong: SongRank
        var bestChannelSong: SongRank?
        var bestArtSong: SongRank?

        mutating func add(_ rank: SongRank, name: String, channelId: String?, thumbnail: String?) {
            tally += rank.tally
            uniqueSongs += 1
            if let channelId, bestChannelSong.map({ rank.beats($0) }) ?? true {
                self.channelId = channelId
                bestChannelSong = rank
            }
            if rank.beats(bestSong) {
                self.name = name
                bestSong = rank
            }
            if let thumbnail, bestArtSong.map({ rank.beats($0) }) ?? true {
                self.thumbnail = thumbnail
                bestArtSong = rank
            }
        }
    }

    struct AlbumAccumulator {
        let id: String
        var name: String
        var artistName: String
        var tally: Tally
        var uniqueSongs = 1
        var thumbnail: String?
        var bestSong: SongRank
        var bestArtistSong: SongRank?
        var bestArtSong: SongRank?

        /// Each best-ranked song sets its field, so the name, artist and art agree on the strongest track holding one
        mutating func add(_ rank: SongRank, name: String, artistName: String, thumbnail: String?) {
            tally += rank.tally
            uniqueSongs += 1
            if rank.beats(bestSong) {
                self.name = name
                bestSong = rank
            }
            if !artistName.isEmpty, bestArtistSong.map({ rank.beats($0) }) ?? true {
                self.artistName = artistName
                bestArtistSong = rank
            }
            if let thumbnail, bestArtSong.map({ rank.beats($0) }) ?? true {
                self.thumbnail = thumbnail
                bestArtSong = rank
            }
        }
    }

    /// Ties go by title then ID without building concatenated tie-breaker strings
    static func songComesBefore(_ a: SongEntry, _ b: SongEntry) -> Bool {
        a.song.title != b.song.title ? a.song.title < b.song.title : a.id < b.id
    }

    static func artistComesBefore(_ a: ArtistAccumulator, _ b: ArtistAccumulator) -> Bool {
        a.name != b.name ? a.name < b.name : a.key < b.key
    }

    static func albumComesBefore(_ a: AlbumAccumulator, _ b: AlbumAccumulator) -> Bool {
        a.name != b.name ? a.name < b.name : a.id < b.id
    }

    static func makeRankedTrack(_ ranked: Ranked<SongEntry>) -> ReplayYearStory.RankedTrack {
        ReplayYearStory.RankedTrack(
            id: ranked.item.id,
            track: ranked.item.song.track(id: ranked.item.id),
            plays: ranked.tally.plays,
            minutes: Self.minutes(ranked.tally.seconds),
            thumbnail: ranked.item.song.thumbnail.map { Thumbnail.resized($0, edge: Thumbnail.card) }
        )
    }

    func bestTrack(in songs: [String: Tally]) -> ReplayYearStory.RankedTrack? {
        let ranked = songs.lazy.compactMap { id, tally in
            tracks[id].map { Ranked(item: SongEntry(id: id, song: $0), tally: tally) }
        }
        return Self.top(ranked, 1, by: Self.songComesBefore).first.map(Self.makeRankedTrack)
    }

    /// Deduplicated lowercased artist keys for one song so month and year passes lowercase each name once
    enum SongArtists {
        case none
        case one(key: String, artist: ArtistRef)
        case two(firstKey: String, first: ArtistRef, secondKey: String, second: ArtistRef)
        case many([(key: String, artist: ArtistRef)])

        func forEach(_ visit: (String, ArtistRef) -> Void) {
            switch self {
            case .none:
                break
            case .one(let key, let artist):
                visit(key, artist)
            case .two(let firstKey, let first, let secondKey, let second):
                visit(firstKey, first)
                visit(secondKey, second)
            case .many(let artists):
                for (key, artist) in artists {
                    visit(key, artist)
                }
            }
        }
    }

    /// Resolves unique artists on a song once by lowercased name, avoiding heap collections on single and dual-artist tracks
    /// A case-only duplicate keeps the first name but lends it its channel ID when the first has none
    static func uniqueArtists(of song: Song) -> SongArtists {
        guard let songArtists = song.artists, !songArtists.isEmpty else { return .none }
        if songArtists.count == 1 {
            let only = songArtists[0]
            return .one(key: only.name.lowercased(), artist: only)
        }
        if songArtists.count == 2 {
            let first = songArtists[0]
            let firstKey = first.name.lowercased()
            let second = songArtists[1]
            let secondKey = second.name.lowercased()
            if secondKey == firstKey {
                return .one(key: firstKey, artist: ArtistRef(id: first.id ?? second.id, name: first.name))
            }
            return .two(firstKey: firstKey, first: first, secondKey: secondKey, second: second)
        }
        var indexByKey: [String: Int] = [:]
        indexByKey.reserveCapacity(songArtists.count)
        var unique: [(key: String, artist: ArtistRef)] = []
        unique.reserveCapacity(songArtists.count)
        for artist in songArtists {
            let key = artist.name.lowercased()
            if let index = indexByKey[key] {
                if unique[index].artist.id == nil { unique[index].artist.id = artist.id }
            } else {
                indexByKey[key] = unique.count
                unique.append((key, artist))
            }
        }
        return .many(unique)
    }

    /// Folds a song into its artists by lowercased name, counting each once per song
    static func addArtists(
        _ artists: SongArtists,
        thumbnail: String?,
        rank: SongRank,
        to accumulators: inout [String: ArtistAccumulator]
    ) {
        artists.forEach { key, artist in
            let name = artist.name
            if let index = accumulators.index(forKey: key) {
                accumulators.values[index].add(rank, name: name, channelId: artist.id, thumbnail: thumbnail)
            } else {
                accumulators[key] = ArtistAccumulator(
                    key: key,
                    channelId: artist.id,
                    name: name,
                    tally: rank.tally,
                    thumbnail: thumbnail,
                    bestSong: rank,
                    bestChannelSong: artist.id != nil ? rank : nil,
                    bestArtSong: thumbnail != nil ? rank : nil
                )
            }
        }
    }

    static func buildCollageThumbnails(
        topSongs: [Ranked<SongEntry>],
        albums: [String: AlbumAccumulator].Values
    ) -> [String] {
        var result: [String] = []
        result.reserveCapacity(16)
        var seen: Set<String> = []
        seen.reserveCapacity(16)
        // Resizing only kept covers means duplicates never allocate a resized URL
        let resize = { (url: String, _: String) in Thumbnail.resized(url, edge: Thumbnail.card) }

        uniqueCovers(topSongs.lazy.compactMap(\.item.song.thumbnail), limit: 16, seen: &seen, into: &result, resize)
        guard result.count < 16 else { return result }

        // Only rank album covers when top songs didn't fill all sixteen slots
        let albumCandidates = albums.lazy.compactMap { album in
            album.thumbnail != nil ? Ranked(item: album, tally: album.tally) : nil
        }
        let albumCovers = Self.top(albumCandidates, 32, by: Self.albumComesBefore).lazy.compactMap(\.item.thumbnail)
        uniqueCovers(albumCovers, limit: 16, seen: &seen, into: &result, resize)
        return result
    }

    static func buildFinaleThumbnails(
        topSongs: [ReplayYearStory.RankedTrack],
        topAlbums: [ReplayYearStory.RankedAlbum],
        collage: [String]
    ) -> [String] {
        var result: [String] = []
        result.reserveCapacity(5)
        var seen: Set<String> = []
        let keep = { (url: String, _: String) in url }
        uniqueCovers(topSongs.lazy.compactMap(\.thumbnail), limit: 5, seen: &seen, into: &result, keep)
        uniqueCovers(topAlbums.lazy.compactMap(\.thumbnail), limit: 5, seen: &seen, into: &result, keep)
        uniqueCovers(collage, limit: 5, seen: &seen, into: &result, keep)
        return result
    }

    /// Appends the first of each cover by canonical key until `result` holds `limit`, so size variants never repeat
    static func uniqueCovers<T>(
        _ urls: some Sequence<String>,
        limit: Int = .max,
        seen: inout Set<String>,
        into result: inout [T],
        _ make: (_ url: String, _ key: String) -> T
    ) {
        for url in urls {
            guard result.count < limit else { return }
            let key = Thumbnail.canonicalKey(url)
            if seen.insert(key).inserted { result.append(make(url, key)) }
        }
    }
}
