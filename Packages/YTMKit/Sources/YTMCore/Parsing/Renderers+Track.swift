import Foundation

extension Renderers {
    /// A song or video from a `musicResponsiveListItemRenderer`'s body, nil for rows that open a page, live streams,
    /// and rows without an ID or title.
    static func track(_ renderer: JSON, context: ItemContext = ItemContext()) -> Track? {
        if renderer["navigationEndpoint", "browseEndpoint"].exists { return nil }
        let badges = renderer["badges"].elements
        if badges.contains(where: { $0["liveBadgeRenderer"].exists }) { return nil }

        let flexColumns = renderer["flexColumns"].elements
        guard !flexColumns.isEmpty else { return nil }
        let titleColumn = columnText(flexColumns[0])
        guard let title = titleColumn.text, !title.isEmpty else { return nil }
        let playButton = renderer["overlay", "musicItemThumbnailOverlayRenderer", "content"]["musicPlayButtonRenderer", "playNavigationEndpoint", "watchEndpoint"]
        let watch = playButton.exists ? playButton : titleColumn["runs"][0]["navigationEndpoint", "watchEndpoint"]
        guard let id = renderer["playlistItemData", "videoId"].string ?? watch["videoId"].string, !id.isEmpty else { return nil }

        let type = musicVideoType(watch)
        let isEpisode = type == episodeType
        var linkedArtists: [ArtistRef] = []
        var foundAlbum: AlbumRef?
        var inlineDuration: Int?
        var hasMultiRunSegment = false
        var details: [JSON]?
        if !isEpisode, flexColumns.count > 1 {
            // Single pass extracts linked artists, album and trailing duration without building intermediate arrays
            for i in 1..<flexColumns.count {
                let runs = columnText(flexColumns[i])["runs"].elements
                var segRunCount = 0
                var segSingleText: String?
                for run in runs {
                    let runText = run["text"].string
                    if runText == " • " {
                        if segRunCount == 1, let candidate = segSingleText, let secs = Formatting.seconds(candidate) {
                            inlineDuration = secs
                        } else if segRunCount > 1 {
                            hasMultiRunSegment = true
                        }
                        segRunCount = 0
                        segSingleText = nil
                        continue
                    }
                    segRunCount += 1
                    segSingleText = segRunCount == 1 ? runText : nil
                    if let name = runText {
                        let browse = run["navigationEndpoint", "browseEndpoint"]
                        if let browseId = browse["browseId"].string, !browseId.isEmpty {
                            let kind = PageKind(pageType: browse["browseEndpointContextSupportedConfigs", "browseEndpointContextMusicConfig", "pageType"].string)
                            if kind == .artist || (kind == nil && browseId.hasPrefix("UC")) {
                                linkedArtists.append(ArtistRef(id: browseId, name: name))
                            } else if foundAlbum == nil, kind == .album,
                                      !browseId.hasPrefix(uploadedArtistPrefix), !browseId.hasPrefix(libraryArtistPrefix) {
                                foundAlbum = AlbumRef(id: browseId, name: name)
                            }
                        }
                    }
                }
                if segRunCount == 1, let candidate = segSingleText, let secs = Formatting.seconds(candidate) {
                    inlineDuration = secs
                } else if segRunCount > 1 {
                    hasMultiRunSegment = true
                }
            }
        }
        func getDetails() -> [JSON] {
            if let details { return details }
            var flat: [JSON] = []
            if flexColumns.count > 1 {
                flat.reserveCapacity(flexColumns.count * 3)
                for i in 1..<flexColumns.count {
                    for run in columnText(flexColumns[i])["runs"].elements { flat.append(run) }
                }
            }
            details = flat
            return flat
        }
        var builtSegments: [[JSON]]?
        func getSegments() -> [[JSON]] {
            if let builtSegments { return builtSegments }
            var built: [[JSON]] = []
            if flexColumns.count > 1 {
                for i in 1..<flexColumns.count {
                    built += Renderers.segments(columnText(flexColumns[i]).runs)
                }
            }
            builtSegments = built
            return built
        }
        let dated = isEpisode ? episodeDetails(getSegments(), language: context.language) : nil
        let episode = dated?.text
        var artists: [ArtistRef]
        if episode != nil {
            let episodeRuns = getDetails()
            artists = shows(episodeRuns)
            if artists.isEmpty { artists = Self.linkedArtists(episodeRuns) }
        } else {
            artists = linkedArtists
            if artists.isEmpty { artists = unlinkedArtists(getSegments(), language: context.language) }
            if artists.isEmpty { artists = context.artists }
        }
        let fixed = renderer["fixedColumns"][0]
        let duration = columnText(fixed).text.flatMap(Formatting.seconds)
            ?? inlineDuration
            ?? (isEpisode || hasMultiRunSegment ? getSegments().reversed().lazy.compactMap { Formatting.seconds(text($0)) }.first : nil)

        let thumbnails = Thumbnail.list(in: renderer)
        // Without a video type, a wide thumbnail means a video, album tracks are songs.
        let first = thumbnails[0]
        let isVideo = isVideo(type: type, context: context) ?? (context.album == nil && first.exists && first["width"].int != first["height"].int)
        let resolvedAlbum = isEpisode ? album(getDetails()) ?? context.album : foundAlbum ?? context.album

        var track = Track(
            id: id,
            title: title,
            artists: artists,
            album: resolvedAlbum,
            duration: duration,
            thumbnail: Thumbnail.pick(thumbnails, edge: Thumbnail.row),
            trackNumber: renderer["index"].text.flatMap { Int($0) },
            isVideo: isVideo,
            isUpload: type == uploadType,
            isExplicit: isExplicit(badges),
            episode: episode,
            showId: episode == nil ? nil : showId(getDetails())
        )
        if context.entries { track.setVideoId = renderer["playlistItemData", "playlistSetVideoId"].string }
        if track.isUpload { track.uploadEntity = uploadEntity(in: renderer) }
        track.published = dated?.day
        let menu = renderer["menu"]
        if menu.exists { track.rating = Rating(menu: menu) }
        // On an album the play button can point to the video while the credits still name the song
        if type == "MUSIC_VIDEO_TYPE_OMV", context.album?.id.hasPrefix("MPRE") == true,
           let duration, duration > 0, let song = creditedSong(in: menu), song != id {
            track.id = song
            track.isVideo = false
        }
        return track
    }

    /// Leave missing or conflicting links for the album's playlist to settle
    private static func creditedSong(in menu: JSON) -> String? {
        var song: String?
        for item in menu["menuRenderer", "items"].elements {
            guard let id = item["menuNavigationItemRenderer", "navigationEndpoint", "browseEndpoint", "browseId"].string,
                  id.hasPrefix(Credit.prefix) else { continue }
            guard let candidate = try? YTMusic.videoId(String(id.dropFirst(Credit.prefix.count))),
                  song == nil || song == candidate else { return nil }
            song = candidate
        }
        return song
    }

    /// Rows and queue items carry it in badges, song tiles in subtitleBadges
    static func isExplicit(_ badges: [JSON]) -> Bool {
        badges.contains { iconType($0) == "MUSIC_EXPLICIT_BADGE" }
    }

    static func isExplicit(_ badges: JSON.Elements) -> Bool {
        badges.contains { iconType($0) == "MUSIC_EXPLICIT_BADGE" }
    }

    /// YouTube's AI label in an `ANDROID_MUSIC /next` answer, icon and English text both, so no other info badge counts
    static func isAITagged(next: JSON) -> Bool {
        next["playerOverlays", "playerOverlayRenderer", "subtitleBadges"].elements.contains {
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
