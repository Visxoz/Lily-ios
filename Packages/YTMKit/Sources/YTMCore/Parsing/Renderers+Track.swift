import Foundation

extension Renderers {
    /// A song or video from a `musicResponsiveListItemRenderer`'s body; nil for rows that open a page, live streams,
    /// and rows without an ID or title.
    static func track(_ renderer: JSON, context: ItemContext = ItemContext()) -> Track? {
        if renderer["navigationEndpoint", "browseEndpoint"].exists { return nil }
        let badges = renderer["badges"].array
        if badges.contains(where: { $0["liveBadgeRenderer"].exists }) { return nil }

        let columns = renderer["flexColumns"].array.map(columnText)
        guard let titleRuns = columns.first?.runs, let title = columns.first?.text, !title.isEmpty else { return nil }
        let playButton = renderer["overlay", "musicItemThumbnailOverlayRenderer", "content", "musicPlayButtonRenderer", "playNavigationEndpoint", "watchEndpoint"]
        let watch = playButton.exists ? playButton : titleRuns.first?["navigationEndpoint", "watchEndpoint"] ?? .missing
        guard let id = renderer["playlistItemData", "videoId"].string ?? watch["videoId"].string, !id.isEmpty else { return nil }

        let detailColumns = columns.dropFirst().map(\.runs)
        let details = detailColumns.flatMap { $0 }
        var builtSegments: [[JSON]]?
        func getSegments() -> [[JSON]] {
            if let builtSegments { return builtSegments }
            let built = detailColumns.flatMap(Renderers.segments)
            builtSegments = built
            return built
        }
        let type = musicVideoType(watch)
        let dated = type == episodeType ? episodeDetails(getSegments(), language: context.language) : nil
        let episode = dated?.text
        var artists = episode == nil ? Self.artists(details, type: type, language: context.language, else: getSegments()) : shows(details)
        if artists.isEmpty { artists = episode == nil ? context.artists : linkedArtists(details) }
        let fixed = renderer["fixedColumns"][0]
        let duration = columnText(fixed).text.flatMap(Formatting.seconds)
            ?? getSegments().lazy.compactMap { Formatting.seconds(text($0)) }.last

        let thumbnails = Thumbnail.list(in: renderer)
        // Without a video type, a wide thumbnail means a video; album tracks are songs.
        let first = thumbnails[0]
        let isVideo = isVideo(type: type, context: context) ?? (context.album == nil && first.exists && first["width"].int != first["height"].int)

        var track = Track(
            id: id,
            title: title,
            artists: artists,
            album: album(details) ?? context.album,
            duration: duration,
            thumbnail: Thumbnail.pick(thumbnails, edge: Thumbnail.row),
            trackNumber: renderer["index"].text.flatMap { Int($0) },
            isVideo: isVideo,
            isUpload: type == uploadType,
            isExplicit: isExplicit(badges),
            episode: episode,
            showId: episode == nil ? nil : showId(details)
        )
        if context.entries { track.setVideoId = renderer["playlistItemData", "playlistSetVideoId"].string }
        if track.isUpload { track.uploadEntity = uploadEntity(in: renderer) }
        track.published = dated?.day
        track.rating = Rating(menu: renderer["menu"])
        return track
    }

    /// Rows and queue items carry it in badges, song tiles in subtitleBadges
    static func isExplicit(_ badges: [JSON]) -> Bool {
        badges.contains { iconType($0) == "MUSIC_EXPLICIT_BADGE" }
    }

    /// YouTube's AI label in an `ANDROID_MUSIC /next` answer, icon and English text both, so no other info badge counts
    static func isAITagged(next: JSON) -> Bool {
        next["playerOverlays", "playerOverlayRenderer", "subtitleBadges"].array.contains {
            iconType($0) == "INFO_OUTLINE" && $0["musicInlineBadgeRenderer", "label", "runs"][0]["text"].string == "AI"
        }
    }

    private static func iconType(_ badge: JSON) -> String? {
        badge["musicInlineBadgeRenderer", "icon", "iconType"].string
    }

    static func columnText(_ column: JSON) -> JSON {
        column.first("musicResponsiveListItemFlexColumnRenderer", "musicResponsiveListItemFixedColumnRenderer")["text"]
    }
}
