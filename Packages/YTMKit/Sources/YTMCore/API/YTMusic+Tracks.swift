import Foundation

extension YTMusic {
    /// What playing a card queues; for an artist, its top songs without the discography the page fetches.
    @concurrent
    public func tracks(of card: Card) async throws -> [Track] {
        switch card.kind {
        case .album: try await albumPage(card.id).headerTracks
        case .playlist, .podcast: try await playlistTracks(card.id)
        // The first batch alone, as Play goes by the page
        case .artist where Renderers.isUploadPage(card.id): try await uploadedArtistPage(card.id).headerTracks
        case .artist: try await artist(card.id, songsOnly: true).songs
        case .genre, .song: []
        }
    }

    @concurrent
    public func playlistTracks(_ playlistId: String) async throws -> [Track] {
        try await playlistTracks(playlistId, limit: Self.cap(for: playlistId), asOwner: true)
    }

    /// Throws rather than end short, so a downloaded or exported playlist never loses songs to a bad connection.
    @concurrent
    public func wholePlaylistTracks(_ playlistId: String) async throws -> [Track] {
        try await playlistTracks(playlistId, limit: Self.cap(for: playlistId), asOwner: true, whole: true)
    }

    /// Read off the byline YouTube's queue gives the song
    @concurrent
    public func album(ofSong videoId: String) async throws -> AlbumRef {
        let reply = try await innerTube.post(
            "music/get_queue", body: ["videoIds": [try Self.videoId(videoId)]], authenticated: false, needsVisitorData: false,
            fieldMask: FieldMasks.songAlbum
        )
        let song = Renderers.panelVideo(reply["queueDatas"][0]["content"])
        guard let album = Renderers.album(song["longBylineText"].runs) else {
            throw YTMError(.notFound, String(localized: "YouTube has no album for this song."))
        }
        return album
    }

    /// Found by title and artists. Uploads, such as slowed or sped-up edits, have none.
    @concurrent
    public func songVersion(of video: Track) async throws -> Track? {
        guard case .tracks(let found)? = try await search("\(video.title) \(video.artistNames)", .songs) else { return nil }
        return found.tracks.first { !$0.isVideo && Self.isSongVersion(of: video, $0) }
    }

    /// Other takes of the song, songs then videos as live takes often are
    @concurrent
    public func otherVersions(of track: Track) async throws -> [Track] {
        let title = LyricsMatch.songTitle(track)
        let query = "\(LyricsMatch.bareTitle(title)) \(track.artistNames)"
        async let videos = try? search(query, .videos, retries: 0, bulk: false)
        let songs = try await search(query, .songs, bulk: false)
        let key = LyricsMatch.workKey(title)
        var seen: Set<String> = [track.id]
        var matches: [Track] = []
        for case .tracks(let found)? in [songs, await videos] {
            for version in found.tracks where !seen.contains(version.id) && version.isBy(anyOf: track.artists) {
                let name = LyricsMatch.songTitle(version)
                guard name == title || LyricsMatch.workKey(name) == key else { continue }
                seen.insert(version.id)
                matches.append(version)
            }
        }
        return matches
    }

    @concurrent
    public func suggestions(for query: String, onMiss: @Sendable () async throws -> Void = {}) async -> [String] {
        let prefix = SearchShelfKey.normalise(query)
        guard !Task.isCancelled, !prefix.isEmpty, !JamInvite.isPrivateText(query) else { return [] }
        let cache = apiCache
        let locale = innerTube.currentLocale()
        let key = APICache.localeKey(prefix, locale)
        // Backspacing to a prefix we've seen can skip the typing delay too.
        if let hit = cache.suggestions.cached(key) { return hit }
        guard (try? await onMiss()) != nil, cache === apiCache else { return [] }
        // An empty answer may be a layout we can't read, give it another go next time
        return (try? await cache.suggestions.value(for: key, keep: { !$0.isEmpty }) { [innerTube] in
            let response = try await innerTube.post(
                "music/get_search_suggestions", body: ["input": query], authenticated: false, needsVisitorData: false,
                fieldMask: FieldMasks.searchSuggestions, locale: locale
            )
            return Renderers.suggestions(in: response)
        }) ?? []
    }

    /// Only the same title by one of the same artists counts, so an edit is never swapped for the original or a
    /// namesake by someone else. Labels such as "(Official Video)" and the artist a video leads with aside.
    static func isSongVersion(of video: Track, _ song: Track) -> Bool {
        func same(_ a: ArtistRef, _ b: ArtistRef) -> Bool {
            if let id = a.id, id == b.id { return true }
            // Only ASCII letters fold.
            return a.name.utf8.elementsEqual(b.name.utf8) { asciiLower($0) == asciiLower($1) }
        }
        guard song.artists.contains(where: { s in video.artists.contains { same(s, $0) } }) else { return false }
        let videoTitle = LyricsMatch.songTitle(video), songTitle = LyricsMatch.songTitle(song)
        // The raw titles' versions too, lest a version after a bare "ft." credit be cut with it
        return LyricsMatch.title(videoTitle).caseInsensitiveCompare(LyricsMatch.title(songTitle)) == .orderedSame
            && LyricsMatch.versions(videoTitle) == LyricsMatch.versions(songTitle)
            && LyricsMatch.creditTail(videoTitle) == LyricsMatch.creditTail(songTitle)
    }

    private static func asciiLower(_ byte: UInt8) -> UInt8 {
        (0x41...0x5A).contains(byte) ? byte | 0x20 : byte
    }
}

extension Renderers {
    static func suggestions(in response: JSON) -> [String] {
        var out: [String] = []
        func read(_ list: JSON) {
            for item in list["contents"].elements {
                if let text = item["searchSuggestionRenderer", "suggestion"].text, !text.isEmpty {
                    out.append(text)
                }
            }
        }
        for section in response["contents"].elements {
            read(section["searchSuggestionsSectionRenderer"])
            // Some visitor IDs always get them in a shelf instead
            for shelf in section["sectionListRenderer", "contents"].elements { read(shelf["musicShelfRenderer"]) }
        }
        return out
    }
}
