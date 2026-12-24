import Foundation

extension YTMusic {
    /// A peer can suggest an ID, only YouTube can tell us what it is
    @concurrent
    package func jamTracks(videoIds: [String]) async throws -> [Track] {
        guard !videoIds.isEmpty, videoIds.count <= JamMessage.queueLimit else { throw YTMError.unreadable }
        let ids = try videoIds.map(Self.videoId)
        let locale = innerTube.currentLocale()
        let response = try await innerTube.post(
            "music/get_queue", body: ["videoIds": ids],
            authenticated: false, needsVisitorData: false, fieldMask: FieldMasks.jamTrack, locale: locale
        )
        var wanted = Set(ids)
        return response["queueDatas"].elements.prefix(ids.count).compactMap { row in
            let item = Renderers.panelVideo(row["content"])
            guard let track = Renderers.queueTrack(item, language: locale.hl),
                  track.seedsRadio, wanted.remove(track.id) != nil else { return nil }
            return track
        }
    }

    /// Asked as the account when signed in, so private playlists' radios play.
    @concurrent
    public func radio(playlistId: String) async throws -> [Track] {
        let cache = apiCache
        let locale = innerTube.currentLocale()
        return try await cache.playlistRadios.value(for: APICache.localeKey(playlistId, locale)) { [innerTube] in
            let next = try await innerTube.next(
                ["playlistId": playlistId, "params": Self.radioParams],
                authenticated: true, fieldMask: FieldMasks.radio(authenticated: true), locale: locale
            )
            let tracks = try Renderers.queue(in: next, language: locale.hl)
            cache.rememberDurations(of: tracks)
            return tracks
        }
    }

    /// The song itself then about 50 more, as its watch link opens, callers already holding it drop it as a repeat.
    @concurrent
    public func radio(videoId: String) async throws -> [Track] {
        let cache = apiCache
        let locale = innerTube.currentLocale()
        // A download and the player can share one call, a later radio still gets a fresh mix
        return try await cache.coalesceVideoRadio(for: videoId, locale: locale) { [innerTube] in
            let next = try await innerTube.next(
                ["videoId": videoId, "playlistId": "RDAMVM" + videoId, "params": Self.radioParams],
                authenticated: false, fieldMask: FieldMasks.radio(authenticated: false), locale: locale
            )
            let tracks = try Renderers.queue(in: next, language: locale.hl)
            if tracks.first?.id == videoId { cache.storeTabIds(from: next, for: videoId) }
            cache.rememberDurations(of: tracks)
            return tracks
        }
    }

    public static func radioId(forPlaylist id: String) -> String { "RDAMPL" + id }

    /// The params YouTube Music's player starts a radio with.
    private static let radioParams = "wAEB8gECeAE%3D"
}

extension InnerTube {
    func next(
        _ target: [String: String], authenticated: Bool, fieldMask: String? = nil, locale: ContentLocale? = nil
    ) async throws -> JSON {
        var body: [String: Any] = [
            "enablePersistentPlaylistPanel": true,
            "isAudioOnly": true,
            "tunerSettingValue": "AUTOMIX_SETTING_NORMAL",
        ]
        body.merge(target) { $1 }
        return try await post("next", body: body, authenticated: authenticated, needsVisitorData: false, fieldMask: fieldMask, locale: locale)
    }
}

extension Renderers {
    static func watchNextTabs(_ next: JSON) -> [JSON] {
        next["contents", "singleColumnMusicWatchNextResultsRenderer", "tabbedRenderer", "watchNextTabbedResultsRenderer", "tabs"]
            .elements.map { $0["tabRenderer"] }
    }

    static func queuePanel(in next: JSON) -> JSON? {
        watchNextTabs(next).lazy
            .map { $0["content", "musicQueueRenderer", "content", "playlistPanelRenderer"] }
            .first(where: \.exists)
    }

    static let lyricsTab = "MUSIC_PAGE_TYPE_TRACK_LYRICS"
    static let relatedTab = "MUSIC_PAGE_TYPE_TRACK_RELATED"

    /// The browse ID of the tab opening `pageType`, which a song without that tab, or with it greyed out, leaves out
    static func tabBrowseId(in tabs: [JSON], pageType: String) -> String? {
        tabs.lazy.compactMap { tab -> String? in
            let browse = tab["endpoint", "browseEndpoint"]
            guard tab["unselectable"].bool != true, Renderers.pageType(browse) == pageType,
                  let id = browse["browseId"].string, !id.isEmpty
            else { return nil }
            return id
        }.first
    }

    /// The Related tab's shelves, songs playing with their radio, the artist's About shelf has no section
    static func related(in response: JSON, language: String) -> [Section] {
        // Carousels like Windows, as the panel draws no grids
        sections(response["contents", "sectionListRenderer"], context: ItemContext(language: language), mode: .radio, layout: .carousel)
    }

    /// Fails when there is no queue, which is how YouTube answers for a radio it can't make.
    static func queue(in next: JSON, language: String) throws -> [Track] {
        guard let panel = queuePanel(in: next) else {
            throw YTMError(.notFound, String(localized: "YouTube has no radio for this."))
        }
        return panel["contents"].elements.compactMap { item in
            queueTrack(panelVideo(item), language: language)
        }
    }

    /// A song can come wrapped with its video, with the song first
    static func panelVideo(_ item: JSON) -> JSON {
        let direct = item["playlistPanelVideoRenderer"]
        return direct.exists ? direct : item["playlistPanelVideoWrapperRenderer", "primaryRenderer", "playlistPanelVideoRenderer"]
    }

    /// The byline's first part names the artists and, for songs, the second the album.
    static func queueTrack(_ renderer: JSON, language: String) -> Track? {
        guard let id = renderer["videoId"].string, !id.isEmpty,
              let title = renderer["title"].text, !title.isEmpty
        else { return nil }
        let segments = segments(renderer["longBylineText"].runs)
        let byline = segments.first ?? []
        let type = musicVideoType(renderer["navigationEndpoint", "watchEndpoint"])

        let thumbnails = renderer["thumbnail", "thumbnails"]
        let first = thumbnails[0]
        // Without a video type, videos show by their wide thumbnails, and an item without any counts as one.
        let isVideo = isVideo(type: type) ?? !(first.exists && first["width"].int == first["height"].int)

        var track = Track(
            id: id,
            title: title,
            artists: artists(byline, type: type, language: language, else: [byline]),
            album: isVideo ? nil : segments.dropFirst().first.flatMap(album),
            duration: renderer["lengthText"].text.flatMap(Formatting.seconds),
            thumbnail: Thumbnail.pick(thumbnails, edge: Thumbnail.row),
            isVideo: isVideo,
            isUpload: type == uploadType,
            isExplicit: isExplicit(renderer["badges"].elements),
            episode: type == episodeType ? "" : nil,
            showId: type == episodeType ? showId(byline) : nil
        )
        track.rating = Rating(menu: renderer["menu"])
        return track
    }
}
