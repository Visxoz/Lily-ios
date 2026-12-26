extension FieldMasks {
    /// The first reply can use either layout. Later replies only carry a batch of rows.
    private struct TrackList {
        let first: String
        let more: String

        init(authenticated: Bool, rows: Rows) {
            let prefix = context(authenticated: authenticated)
            first = "\(prefix)contents("
                + "twoColumnBrowseResultsRenderer.secondaryContents.sectionListRenderer.contents(\(rows.shelves)),"
                + "singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents(\(rows.shelves)))"
            more = "\(prefix)continuationContents(musicPlaylistShelfContinuation\(rows.playlist),musicShelfContinuation\(rows.shelf)),"
                + "onResponseReceivedActions.appendContinuationItemsAction.continuationItems(\(rows.items),\(contItem))"
        }
    }

    private static let publicTracks = TrackList(authenticated: false, rows: publicPlaylist)
    private static let accountTracks = TrackList(authenticated: true, rows: accountRows)
    private static let uploadedTracks = TrackList(authenticated: true, rows: Rows(uploadRow)).more

    static func playlistTracks(authenticated: Bool) -> String {
        authenticated ? accountTracks.first : publicTracks.first
    }

    static func playlistContinuation(authenticated: Bool, includeDeleteMenu: Bool = false) -> String {
        guard authenticated else { return publicTracks.more }
        return includeDeleteMenu ? uploadedTracks : accountTracks.more
    }

    static let ids = Rows(videoIdRow, episode: videoIdMultiRow)
    private static let publicIds = TrackList(authenticated: false, rows: ids)
    private static let accountIds = TrackList(authenticated: true, rows: ids)

    /// Just the video and entry IDs for duplicate checks
    static func videoIdsOnly(authenticated: Bool) -> String {
        authenticated ? accountIds.first : publicIds.first
    }

    /// A playlist's headers and shelves in either layout
    /// YouTube refuses the whole request if the tab's contents name musicDetailHeaderRenderer
    static func playlistLayouts(responsive: String, detail: String, editable: String, shelves: String) -> String {
        "header(\(responsive),\(detail),\(editable)),"
            + "contents("
            + "twoColumnBrowseResultsRenderer("
            + "tabs.tabRenderer.content.sectionListRenderer.contents(\(responsive),\(editable)),"
            + "secondaryContents.sectionListRenderer.contents(\(shelves))),"
            + "singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents(\(shelves)))"
    }

    /// The first batch's IDs and the song count, so a change shows without loading the list
    static func playlistStamp(authenticated: Bool) -> String {
        let responsive = "musicResponsiveHeaderRenderer.secondSubtitle\(textPlain)"
        let detail = "musicDetailHeaderRenderer.secondSubtitle\(textPlain)"
        let editable = "musicEditablePlaylistDetailHeaderRenderer.header(\(responsive),\(detail))"
        return context(authenticated: authenticated)
            + playlistLayouts(responsive: responsive, detail: detail, editable: editable, shelves: ids.shelves)
    }

    static func videoIdsContinuation(authenticated: Bool) -> String {
        authenticated ? accountIds.more : publicIds.more
    }

    private static func makePlaylistPage(authenticated: Bool) -> String {
        let rows = authenticated ? accountRows : publicPlaylist
        let buttons = authenticated ? ",buttons.\(saveButton)" : ""
        let responsive = "musicResponsiveHeaderRenderer(\(responsiveCore),\(facepile)\(buttons))"
        let detail = "musicDetailHeaderRenderer(\(detailCore))"
        let editable = "musicEditablePlaylistDetailHeaderRenderer(editHeader.musicPlaylistEditHeaderRenderer.privacy,header(\(responsive),\(detail)))"
        return context(authenticated: authenticated)
            + playlistLayouts(responsive: responsive, detail: detail, editable: editable, shelves: rows.shelves)
    }

    private static let playlistPages = AccountPair(makePlaylistPage)

    /// Playlist page with ownership/save header plus first batch of tracks
    static func playlistPage(authenticated: Bool) -> String {
        playlistPages[authenticated]
    }

    private static func makeAlbum(authenticated: Bool, isUpload: Bool) -> String {
        // Keep buttons even signed out because albumPlaylistId falls back to header buttons' menuRenderer
        let buttons = authenticated ? "buttons(\(headerMenu),\(saveButton))" : "buttons.\(headerMenu)"
        let responsive = "musicResponsiveHeaderRenderer(\(responsiveCore),\(buttons))"
        let detail = "musicDetailHeaderRenderer(\(detailCore),menu.\(headerMenu))"
        // Album rows reuse the header cover and only list tracks
        let row = makeRow(
            authenticated: authenticated, thumbnail: false, browse: .none,
            menuItems: isUpload ? uploadDeleteMenuItems : creditsMenuItems, extra: "index\(textPlain)"
        )
        let versions = "musicCarouselShelfRenderer(header.musicCarouselShelfBasicHeaderRenderer.title\(textPlain),contents.\(twoRow))"
        return context(authenticated: authenticated)
            + "microformat.microformatDataRenderer.urlCanonical,"
            + "header(\(responsive),\(detail)),"
            + "contents("
            + "twoColumnBrowseResultsRenderer("
            + "tabs.tabRenderer.content.sectionListRenderer.contents.\(responsive),"
            + "secondaryContents.sectionListRenderer.contents(musicShelfRenderer.contents.\(row),\(versions))),"
            + "singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents(musicShelfRenderer.contents.\(row),\(versions)))"
    }

    private static let albumAuthenticated = makeAlbum(authenticated: true, isUpload: false)
    private static let albumUnauthenticated = makeAlbum(authenticated: false, isUpload: false)
    private static let albumAuthenticatedUpload = makeAlbum(authenticated: true, isUpload: true)
    private static let albumUnauthenticatedUpload = makeAlbum(authenticated: false, isUpload: true)

    /// Album page with header, numbered track list and Other versions carousel
    static func album(authenticated: Bool, isUpload: Bool) -> String {
        switch (authenticated, isUpload) {
        case (true, false): albumAuthenticated
        case (false, false): albumUnauthenticated
        case (true, true): albumAuthenticatedUpload
        case (false, true): albumUnauthenticatedUpload
        }
    }

    /// Album video IDs alone for Release Radar release-date lookups
    static let radarAlbum: String = {
        let shelf = "musicShelfRenderer.contents.musicResponsiveListItemRenderer(playlistItemData.videoId,\(playNav).watchEndpoint.videoId)"
        return "contents("
            + "twoColumnBrowseResultsRenderer.secondaryContents.sectionListRenderer.contents.\(shelf),"
            + "singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents.\(shelf))"
    }()

    private static let artistName =
        "musicImmersiveHeaderRenderer(title\(textPlain),shareEndpoint.shareEntityEndpoint.serializedShareEntity)"

    private static func makeArtist(authenticated: Bool) -> String {
        let listItem = authenticated ? accountRow : publicRow
        let immersiveHeader =
            "musicImmersiveHeaderRenderer("
            + "title\(textPlain),description\(textPlain),thumbnail.musicThumbnailRenderer.\(thumbs),"
            + "shareEndpoint.shareEntityEndpoint.serializedShareEntity,"
            + "subscriptionButton.subscribeButtonRenderer(subscriberCountText\(textPlain),subscribed,channelId),"
            + "startRadioButton.buttonRenderer.navigationEndpoint(watchEndpoint.playlistId,\(watchPlaylistEp)))"
        // musicVisualHeaderRenderer is rare and small, keeping it whole avoids schema drift on channel pages
        return context(authenticated: authenticated)
            + "header(\(immersiveHeader),musicVisualHeaderRenderer),\(sectionContents)("
            + "musicShelfRenderer(title\(textPlain),bottomEndpoint.\(routeEp),contents.\(listItem)),"
            + "musicCarouselShelfRenderer(header.musicCarouselShelfBasicHeaderRenderer("
            + "title\(textPlain),moreContentButton.buttonRenderer.navigationEndpoint.\(routeEp)),contents(\(twoRow),\(listItem))))"
    }

    private static let artists = AccountPair(makeArtist)

    /// Artist page with header, top songs and release/related carousels
    static func artist(authenticated: Bool) -> String {
        artists[authenticated]
    }

    /// Play needs the songs and the videos in the carousels, plus the channel behind an alias
    private static func makeArtistTracks(authenticated: Bool) -> String {
        let listItem = authenticated ? accountRow : publicRow
        return context(authenticated: authenticated)
            + "header(\(artistName),musicVisualHeaderRenderer),\(sectionContents)("
            + "musicShelfRenderer(contents.\(listItem)),musicCarouselShelfRenderer(header.musicCarouselShelfBasicHeaderRenderer.title\(textPlain),"
            + "contents(\(twoRow(links: watchEp)),\(listItem))))"
    }

    private static let artistTracks = AccountPair(makeArtistTracks)

    static func artistSongs(authenticated: Bool) -> String {
        artistTracks[authenticated]
    }

    /// Artist releases alone for Release Radar, skipping top songs, bio, banner and radio buttons
    static let artistReleases =
        "header(\(artistName),musicVisualHeaderRenderer(title\(textPlain))),\(sectionContents)"
        + ".musicCarouselShelfRenderer(header.musicCarouselShelfBasicHeaderRenderer("
        + "title\(textPlain),moreContentButton.buttonRenderer.navigationEndpoint.\(routeEp)),contents.\(twoRow))"

    /// Artist header portraits and alias share token alone, skipping shelves and biography
    static let artistThumbnail =
        "header(musicImmersiveHeaderRenderer(thumbnail.musicThumbnailRenderer.\(thumbs),"
        + "shareEndpoint.shareEntityEndpoint.serializedShareEntity),musicVisualHeaderRenderer)"

    /// Artist discography grid (`MPAD`) for full album/single lists
    static let artistDiscography =
        "header.musicHeaderRenderer.title\(textPlain),\(sectionContents).gridRenderer\(cardGrid)"

    private static func makePodcastHeader(authenticated: Bool) -> String {
        let buttons = authenticated ? ",buttons.\(saveButton)" : ""
        let responsive =
            "musicResponsiveHeaderRenderer(title\(textPlain),straplineTextOne\(textPlain),\(descriptionShelf),thumbnail\(thumbRenderer)\(buttons))"
        let detail = "musicDetailHeaderRenderer(title\(textPlain),description\(textPlain),thumbnail\(thumbRenderer))"
        return context(authenticated: authenticated)
            + "header(\(responsive),\(detail)),"
            + "contents.twoColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents.\(responsive)"
    }

    private static let podcastHeaders = AccountPair(makePodcastHeader)

    /// Podcast show header (`MPSP`) without duplicating the episodes list
    static func podcastHeader(authenticated: Bool) -> String {
        podcastHeaders[authenticated]
    }
}
