import Foundation

/// `X-Goog-FieldMask` filters that keep only the fields our parsers read from InnerTube
enum FieldMasks {
    // MARK: - Shared building blocks

    static let textPlain = "(simpleText,runs.text)"

    // These tiny configs hold the page or video type. Repeating the full paths in a playlist
    // request adds over a kilobyte to the headers.
    private static let browseEp = "browseEndpoint(browseId,browseEndpointContextSupportedConfigs)"
    private static let routeEp = "browseEndpoint(browseId,params,browseEndpointContextSupportedConfigs)"
    private static let watchEp = "watchEndpoint(videoId,playlistId,watchEndpointMusicSupportedConfigs)"
    private static let watchTrackEp = "watchEndpoint(videoId,watchEndpointMusicSupportedConfigs)"
    private static let watchPlaylistEp = "watchPlaylistEndpoint.playlistId"
    private static let textBrowse = ".runs(text,navigationEndpoint.\(browseEp))"
    private static let textNav = "(simpleText,runs(text,navigationEndpoint(\(browseEp),\(watchTrackEp))))"
    private static let homeTextNav = "(simpleText,runs(text,navigationEndpoint(\(browseEp),\(watchEp))))"
    private static let headerSearchTitle = "(simpleText,runs(text,navigationEndpoint(\(routeEp),searchEndpoint.query)))"
    private static let headerRouteTitle = "(simpleText,runs(text,navigationEndpoint.\(routeEp)))"
    private static let thumbs = "thumbnail.thumbnails"
    private static let thumbRenderer = "(musicThumbnailRenderer.\(thumbs),croppedSquareThumbnailRenderer.\(thumbs))"
    // nextRadioContinuationData is invalid on sectionList, musicShelf and grid continuations
    private static let contData = "continuations.nextContinuationData.continuation"
    private static let contItem =
        "continuationItemRenderer.continuationEndpoint(continuationCommand.token,commandExecutorCommand.commands.continuationCommand.token)"
    private static let rowBadges = "badges(musicInlineBadgeRenderer.icon.iconType,liveBadgeRenderer)"
    private static let sectionContents =
        "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents"
    private static let playNav =
        "overlay.musicItemThumbnailOverlayRenderer.content.musicPlayButtonRenderer.playNavigationEndpoint"
    private static let descriptionShelf = "description.musicDescriptionShelfRenderer.description\(textPlain)"
    private static let facepile =
        "facepile.avatarStackViewModel(text.content,rendererContext.commandContext.onTap.innertubeCommand.\(browseEp))"
    private static let saveButton =
        "toggleButtonRenderer(isToggled,defaultServiceEndpoint.likeEndpoint.status,toggledServiceEndpoint.likeEndpoint.status)"
    private static let headerMenu =
        "menuRenderer(topLevelButtons.buttonRenderer.navigationEndpoint.watchPlaylistEndpoint.playlistId,"
        + "items.menuNavigationItemRenderer.navigationEndpoint.watchPlaylistEndpoint.playlistId)"
    private static let responsiveCore =
        "title\(textPlain),subtitle\(textBrowse),straplineTextOne\(textBrowse),secondSubtitle\(textPlain),"
        + "\(descriptionShelf),thumbnail\(thumbRenderer)"
    private static let detailCore =
        "title\(textPlain),subtitle\(textBrowse),secondSubtitle\(textPlain),description\(textPlain),thumbnail\(thumbRenderer)"

    private static func twoRow(links: String) -> String {
        "musicTwoRowItemRenderer("
            + "title\(textPlain),subtitle\(textBrowse),thumbnailRenderer\(thumbRenderer),"
            + "navigationEndpoint(\(links)),subtitleBadges.musicInlineBadgeRenderer.icon.iconType)"
    }

    private static let twoRow = twoRow(links: "\(browseEp),\(watchEp),\(watchPlaylistEp)")
    private static let cardGrid = "(\(contData),items(\(twoRow),\(contItem)))"

    private static let likeButton = "topLevelButtons.likeButtonRenderer.likeStatus"
    private static let likeStatus = "menu.menuRenderer.\(likeButton)"

    private enum RowBrowse {
        case full
        case checkOnly
        case none
    }

    private static func makeRow(
        authenticated: Bool, text: String = textNav, entries: Bool = false,
        thumbnail: Bool = true, browse: RowBrowse = .full, menuItems: String? = nil, extra: String? = nil
    ) -> String {
        let ids = entries ? "playlistItemData(videoId,playlistSetVideoId)" : "playlistItemData.videoId"
        var fields = "flexColumns.musicResponsiveListItemFlexColumnRenderer.text\(text),"
            + "fixedColumns.musicResponsiveListItemFixedColumnRenderer.text\(textPlain),"
        if thumbnail { fields += "thumbnail\(thumbRenderer)," }
        fields += "\(rowBadges),\(ids),"
        switch browse {
        case .full: fields += "navigationEndpoint.\(browseEp),"
        case .checkOnly: fields += "navigationEndpoint.browseEndpoint.browseId,"
        case .none: break
        }
        fields += "\(playNav).\(watchTrackEp)"
        switch (authenticated, menuItems) {
        case (true, let items?): fields += ",menu.menuRenderer(\(likeButton),\(items))"
        case (true, nil): fields += ",\(likeStatus)"
        case (false, let items?): fields += ",menu.menuRenderer.\(items)"
        case (false, nil): break
        }
        if let extra { fields += ",\(extra)" }
        return "musicResponsiveListItemRenderer(\(fields))"
    }

    // Only playlist walks need the entry IDs to tell repeats from separate copies of the same song
    private static let publicRow = makeRow(authenticated: false)
    private static let accountRow = makeRow(authenticated: true)
    private static let publicTrackRow = makeRow(authenticated: false, browse: .checkOnly)
    private static let playlistRow = makeRow(authenticated: true, entries: true, browse: .checkOnly)
    private static let publicPlaylistRow = makeRow(authenticated: false, entries: true, browse: .checkOnly)
    private static let mixedPlaylistRow = makeRow(authenticated: true, entries: true)
    // Signed-in Home reads watchEndpoint.playlistId on flexColumns to spot Song mixes
    private static let homeListItem = makeRow(authenticated: true, text: homeTextNav)

    private static let multiRow =
        "musicMultiRowListItemRenderer("
        + "title\(textPlain),subtitle.runs.text,secondTitle\(textBrowse),"
        + "thumbnail\(thumbRenderer),onTap.watchEndpoint.videoId,"
        + "playbackProgress.musicPlaybackProgressRenderer.durationText.runs.text)"

    private static let navButton =
        "musicNavigationButtonRenderer(buttonText\(textPlain),solid.leftStripeColor,clickCommand.browseEndpoint(browseId,params))"

    // musicImmersiveCarouselShelfBasicHeaderRenderer is only valid on immersive carousels, never plain carousels
    private static func carouselHeader(avatar: Bool, search: Bool) -> String {
        let title = search ? headerSearchTitle : headerRouteTitle
        let thumb = avatar ? "thumbnail.musicThumbnailRenderer.\(thumbs)," : ""
        let more = search
            ? "moreContentButton.buttonRenderer.navigationEndpoint(\(routeEp),searchEndpoint.query)"
            : "moreContentButton.buttonRenderer.navigationEndpoint.\(routeEp)"
        return "musicCarouselShelfBasicHeaderRenderer(title\(title),\(thumb)\(more))"
    }

    private static let homeCarouselHeader = carouselHeader(avatar: true, search: true)
    private static let browseCarouselHeader = carouselHeader(avatar: false, search: true)
    private static let plainCarouselHeader = carouselHeader(avatar: false, search: false)

    // musicNavigationButtonRenderer is only valid inside carousel and grid shelves, never musicShelfRenderer or immersive carousels,
    // and immersive carousel header stays whole because it is small and uses its own header renderer
    private static func makeSectionListShelves(row: String) -> String {
        let items = "\(row),\(multiRow)"
        return "musicCarouselShelfRenderer(header.\(browseCarouselHeader),contents(\(twoRow),\(items),\(navButton))),"
            + "musicImmersiveCarouselShelfRenderer(header,contents(\(twoRow),\(row))),"
            + "musicShelfRenderer(title\(textPlain),\(contData),bottomEndpoint(\(routeEp),searchEndpoint.query),contents(\(items))),"
            + "gridRenderer(header.gridHeaderRenderer.title\(textPlain),\(contData),items(\(twoRow),\(navButton),\(contItem)))"
    }

    private static let sectionListShelves = makeSectionListShelves(row: publicRow)
    // Signed-in Home has no grids, nav buttons or inner shelf continuations, and only its Podcasts mood has episodes
    private static let homeSectionListShelves =
        "musicCarouselShelfRenderer(header.\(homeCarouselHeader),contents(\(twoRow),\(homeListItem),\(multiRow))),"
        + "musicImmersiveCarouselShelfRenderer(header,contents(\(twoRow),\(homeListItem))),"
        + "musicShelfRenderer(title\(textPlain),bottomEndpoint(\(routeEp),searchEndpoint.query),contents(\(homeListItem),\(multiRow)))"
    private static let sectionList = "(\(contData),contents(\(sectionListShelves)))"
    private static let homeSectionList = "(\(contData),contents(\(homeSectionListShelves)))"

    private struct Rows {
        let items: String
        let playlist: String
        let shelf: String

        init(_ row: String, episode: String = multiRow) {
            items = "\(row),\(episode)"
            playlist = "(\(contData),contents(\(items),\(contItem)))"
            shelf = "(\(contData),contents(\(items)))"
        }

        var shelves: String { "musicPlaylistShelfRenderer\(playlist),musicShelfRenderer\(shelf)" }
    }

    private static let publicRows = Rows(publicRow)
    private static let accountRows = Rows(playlistRow)
    private static let mixedAccountRows = Rows(mixedPlaylistRow)
    private static let publicPlaylist = Rows(publicPlaylistRow)

    private static let videoIdRow =
        "musicResponsiveListItemRenderer(playlistItemData(videoId,playlistSetVideoId),\(playNav).watchEndpoint.videoId)"
    private static let videoIdMultiRow = "musicMultiRowListItemRenderer.onTap.watchEndpoint.videoId"

    private static let historyMenuItems =
        "items.menuServiceItemRenderer(icon.iconType,serviceEndpoint.feedbackEndpoint.feedbackToken)"
    private static let uploadDeleteMenuItems =
        "items.menuNavigationItemRenderer.navigationEndpoint.confirmDialogEndpoint.content"
        + ".confirmDialogRenderer.confirmButton.buttonRenderer.command.musicDeletePrivatelyOwnedEntityCommand.entityId"
    private static let creditsMenuItems =
        "items.menuNavigationItemRenderer.navigationEndpoint.browseEndpoint.browseId"
    private static let uploadRow =
        makeRow(authenticated: true, entries: true, browse: .checkOnly, menuItems: uploadDeleteMenuItems)

    private static func panelItem(authenticated: Bool) -> String {
        let like = authenticated ? ",\(likeStatus)" : ""
        return "playlistPanelVideoRenderer("
            + "videoId,title\(textPlain),longBylineText\(textBrowse),lengthText\(textPlain),"
            + "\(thumbs),badges.musicInlineBadgeRenderer.icon.iconType,"
            + "navigationEndpoint.watchEndpoint.watchEndpointMusicSupportedConfigs.watchEndpointMusicConfig.musicVideoType\(like))"
    }

    private static let publicPanelItem = panelItem(authenticated: false)
    private static let accountPanelItem = panelItem(authenticated: true)
    private static let panelLength = "playlistPanelVideoRenderer(videoId,lengthText\(textPlain))"
    static let jamTrack = "queueDatas.content(\(publicPanelItem),playlistPanelVideoWrapperRenderer.primaryRenderer.\(publicPanelItem))"
    private static let watchNextTab =
        "contents.singleColumnMusicWatchNextResultsRenderer.tabbedRenderer.watchNextTabbedResultsRenderer.tabs.tabRenderer"
    // Keeps `unselectable` so greyed-out tabs are skipped
    private static let watchNextTabsEndpoint = "\(watchNextTab)(unselectable,endpoint.\(browseEp))"
    private static let plainLyricsBody =
        "sectionListRenderer.contents.musicDescriptionShelfRenderer(description\(textPlain),footer\(textPlain)),messageRenderer"

    private static func watchNextPanel(_ item: String) -> String {
        "\(watchNextTab)("
            + "unselectable,endpoint.\(browseEp),"
            + "content.musicQueueRenderer.content.playlistPanelRenderer.contents("
            + "\(item),playlistPanelVideoWrapperRenderer.primaryRenderer.\(item)))"
    }

    // InnerTube adds visitorData only on cold requests that lack a cached ID
    private static let accountContext = "responseContext.serviceTrackingParams,"

    private static func context(authenticated: Bool) -> String {
        authenticated ? accountContext : ""
    }

    // MARK: - Home, Explore & Browse

    private static func makeBrowse(authenticated: Bool) -> String {
        context(authenticated: authenticated)
            + "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer"
            + (authenticated ? homeSectionList : sectionList)
    }

    private static let browseAuthenticated = makeBrowse(authenticated: true)
    private static let browseUnauthenticated = makeBrowse(authenticated: false)

    /// Single-column section-list first pages with their continuation token, omitting sign-out tracking when signed out
    static func browse(authenticated: Bool) -> String {
        authenticated ? browseAuthenticated : browseUnauthenticated
    }

    /// Signed-in Home's first page with the mood chips over it, a mood's own feed lists them unread, so takes `browse`
    static let homeFeed =
        String(browseAuthenticated.dropLast())
        + ",header.chipCloudRenderer.chips.chipCloudChipRenderer(text\(textPlain),navigationEndpoint.browseEndpoint(browseId,params)))"

    /// Signed-in Home's later pages, the only section-list continuations fetched with this shape
    static let homeContinuation =
        "\(accountContext)continuationContents.sectionListContinuation\(homeSectionList)"

    /// Signed-out Home reads only carousels and plain track shelves from Explore, skipping episodes and grids
    static let exploreHome =
        "\(sectionContents)("
        + "musicCarouselShelfRenderer(header.\(plainCarouselHeader),contents(\(twoRow),\(publicRow),\(navButton))),"
        + "musicShelfRenderer(title\(textPlain),bottomEndpoint.\(routeEp),contents.\(publicRow)))"

    /// The page supplies its own title. Keep the playlists and any links to further batches.
    static let charts =
        "\(sectionContents)("
        + "musicCarouselShelfRenderer(header.\(plainCarouselHeader),contents(\(twoRow),\(publicRow))),"
        + "musicShelfRenderer(title\(textPlain),\(contData),bottomEndpoint.\(routeEp),contents.\(publicRow)),"
        + "musicPlaylistShelfRenderer(\(contData),contents(\(publicRow),\(contItem))))"

    /// The two new release grids only contribute their tiles to Explore
    static let releaseTiles = "\(sectionContents)(gridRenderer.items.\(twoRow),musicCarouselShelfRenderer.contents.\(twoRow))"

    /// Moods & genres grid chips alone
    static let moodsAndGenres = "\(sectionContents).gridRenderer.items.\(navButton)"

    /// Single genre page: title header plus playlist carousels and grids
    static let genrePage =
        "header.musicHeaderRenderer.title\(textPlain),"
        + "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer\(sectionList)"

    private static func makeBrowsePage(authenticated: Bool) -> String {
        let shelves = authenticated ? makeSectionListShelves(row: accountRow) : sectionListShelves
        let rows = authenticated ? mixedAccountRows : publicRows
        return context(authenticated: authenticated)
            + "header(musicHeaderRenderer.title\(textPlain),musicDetailHeaderRenderer.title\(textPlain),musicResponsiveHeaderRenderer.title\(textPlain)),"
            + "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer("
            + "\(contData),contents(\(shelves),musicPlaylistShelfRenderer\(rows.playlist)))"
    }

    private static let browsePageAuthenticated = makeBrowsePage(authenticated: true)
    private static let browsePageUnauthenticated = makeBrowsePage(authenticated: false)

    /// Generic browse / "More" pages such as New releases, Charts and artist discographies
    static func browsePage(authenticated: Bool) -> String {
        authenticated ? browsePageAuthenticated : browsePageUnauthenticated
    }

    private static func makeNextBatch(authenticated: Bool) -> String {
        let rows = authenticated ? mixedAccountRows : publicRows
        return context(authenticated: authenticated)
            + "continuationContents("
            + "gridContinuation(\(contData),items(\(twoRow),\(navButton),\(contItem))),"
            + "musicShelfContinuation\(rows.shelf),"
            + "musicPlaylistShelfContinuation\(rows.playlist)),"
            + "onResponseReceivedActions.appendContinuationItemsAction.continuationItems(\(twoRow),\(rows.items),\(contItem))"
    }

    private static let nextBatchAuthenticated = makeNextBatch(authenticated: true)
    private static let nextBatchUnauthenticated = makeNextBatch(authenticated: false)

    /// Shelf and grid continuation batches from `/browse`
    static func nextBatch(authenticated: Bool) -> String {
        authenticated ? nextBatchAuthenticated : nextBatchUnauthenticated
    }

    /// Grid-only continuation batches such as artist discographies (`MPAD`)
    static let gridContinuation =
        "continuationContents.gridContinuation\(cardGrid),"
        + "onResponseReceivedActions.appendContinuationItemsAction.continuationItems(\(twoRow),\(contItem))"

    // MARK: - Playlists, Albums, Artists & Podcasts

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

    private static let ids = Rows(videoIdRow, episode: videoIdMultiRow)
    private static let publicIds = TrackList(authenticated: false, rows: ids)
    private static let accountIds = TrackList(authenticated: true, rows: ids)

    /// Just the video and entry IDs for duplicate checks
    static func videoIdsOnly(authenticated: Bool) -> String {
        authenticated ? accountIds.first : publicIds.first
    }

    /// The first batch's IDs and the song count, so a change shows without loading the list
    /// YouTube refuses the whole request if the tab's contents name musicDetailHeaderRenderer
    static func playlistStamp(authenticated: Bool) -> String {
        let responsive = "musicResponsiveHeaderRenderer.secondSubtitle\(textPlain)"
        let detail = "musicDetailHeaderRenderer.secondSubtitle\(textPlain)"
        let editable = "musicEditablePlaylistDetailHeaderRenderer.header(\(responsive),\(detail))"
        return context(authenticated: authenticated)
            + "header(\(responsive),\(detail),\(editable)),"
            + "contents("
            + "twoColumnBrowseResultsRenderer("
            + "tabs.tabRenderer.content.sectionListRenderer.contents(\(responsive),\(editable)),"
            + "secondaryContents.sectionListRenderer.contents(\(ids.shelves))),"
            + "singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents(\(ids.shelves)))"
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
            + "header(\(responsive),\(detail),\(editable)),"
            + "contents("
            + "twoColumnBrowseResultsRenderer("
            + "tabs.tabRenderer.content.sectionListRenderer.contents(\(responsive),\(editable)),"
            + "secondaryContents.sectionListRenderer.contents(\(rows.shelves))),"
            + "singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents("
            + "\(rows.shelves)))"
    }

    private static let playlistPageAuthenticated = makePlaylistPage(authenticated: true)
    private static let playlistPageUnauthenticated = makePlaylistPage(authenticated: false)

    /// Playlist page with ownership/save header plus first batch of tracks
    static func playlistPage(authenticated: Bool) -> String {
        authenticated ? playlistPageAuthenticated : playlistPageUnauthenticated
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

    private static let artistAuthenticated = makeArtist(authenticated: true)
    private static let artistUnauthenticated = makeArtist(authenticated: false)

    /// Artist page with header, top songs and release/related carousels
    static func artist(authenticated: Bool) -> String {
        authenticated ? artistAuthenticated : artistUnauthenticated
    }

    /// Play needs the songs and the videos in the carousels, plus the channel behind an alias
    private static func makeArtistTracks(authenticated: Bool) -> String {
        let listItem = authenticated ? accountRow : publicRow
        return context(authenticated: authenticated)
            + "header(\(artistName),musicVisualHeaderRenderer),\(sectionContents)("
            + "musicShelfRenderer(contents.\(listItem)),musicCarouselShelfRenderer(header.musicCarouselShelfBasicHeaderRenderer.title\(textPlain),"
            + "contents(\(twoRow(links: watchEp)),\(listItem))))"
    }

    private static let accountArtistTracks = makeArtistTracks(authenticated: true)
    private static let publicArtistTracks = makeArtistTracks(authenticated: false)

    static func artistSongs(authenticated: Bool) -> String {
        authenticated ? accountArtistTracks : publicArtistTracks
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

    private static let podcastHeaderAuthenticated = makePodcastHeader(authenticated: true)
    private static let podcastHeaderUnauthenticated = makePodcastHeader(authenticated: false)

    /// Podcast show header (`MPSP`) without duplicating the episodes list
    static func podcastHeader(authenticated: Bool) -> String {
        authenticated ? podcastHeaderAuthenticated : podcastHeaderUnauthenticated
    }

    // MARK: - Search

    /// Unfiltered search top-result card alone
    static let searchTopResult =
        "contents.tabbedSearchResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents.musicCardShelfRenderer("
        + "title\(textPlain),subtitle\(textBrowse),thumbnail\(thumbRenderer),onTap.\(browseEp))"

    private static func searchShelf(authenticated: Bool, rows: String) -> String {
        context(authenticated: authenticated)
            + "contents.tabbedSearchResultsRenderer.tabs.tabRenderer(selected,content.sectionListRenderer.contents"
            + ".musicShelfRenderer(title\(textPlain),\(contData),contents(\(rows))))"
    }

    private static let cardRow =
        "musicResponsiveListItemRenderer(flexColumns.musicResponsiveListItemFlexColumnRenderer.text(simpleText,runs(text,navigationEndpoint.\(browseEp))),"
        + "thumbnail\(thumbRenderer),navigationEndpoint.\(browseEp))"

    private static let searchAccount = searchShelf(authenticated: true, rows: "\(accountRow),\(multiRow)")
    private static let searchMixed = searchShelf(authenticated: false, rows: publicRows.items)
    private static let searchCards = searchShelf(authenticated: false, rows: cardRow)
    private static let searchTracks = searchShelf(authenticated: false, rows: publicTrackRow)

    /// Album and artist cards have no play button or duration to ask for
    static func search(_ kind: SearchKind?) -> String {
        switch kind {
        case nil: searchTopResult
        case .albums, .artists, .playlists: searchCards
        case .songs, .videos: searchTracks
        case .podcasts, .episodes: searchMixed
        case .library, .uploads: searchAccount
        }
    }

    /// Continuation batch for `/search` (SearchResponse has no onResponseReceivedActions)
    static let searchContinuation =
        "continuationContents.musicShelfContinuation\(publicRows.shelf)"

    /// Search autocomplete strings alone, in either layout YouTube answers with
    static let searchSuggestions =
        "contents(searchSuggestionsSectionRenderer.\(suggestionRows),"
        + "sectionListRenderer.contents.musicShelfRenderer.\(suggestionRows))"
    private static let suggestionRows = "contents.searchSuggestionRenderer.suggestion\(textPlain)"

    // MARK: - Library, History & Uploads

    private static let libraryGridShelf =
        "\(accountContext)continuationContents(sectionListContinuation.contents.gridRenderer\(cardGrid),gridContinuation\(cardGrid))"

    private static let librarySongsShelf =
        accountContext
        + "continuationContents("
        + "sectionListContinuation.contents.musicShelfRenderer(\(contData),contents.\(playlistRow)),"
        + "musicShelfContinuation(\(contData),contents.\(playlistRow)))"

    private static let cardShelf = "(\(contData),contents.\(cardRow))"

    private static let libraryArtistsShelf =
        accountContext
        + "continuationContents("
        + "sectionListContinuation.contents(gridRenderer\(cardGrid),musicShelfRenderer\(cardShelf)),"
        + "gridContinuation\(cardGrid),musicShelfContinuation\(cardShelf))"

    /// Library list shelf masks tailored to each list's renderer shape
    static func libraryShelf(_ list: LibraryList) -> String {
        switch list {
        case .playlists, .albums, .podcasts: libraryGridShelf
        case .songs: librarySongsShelf
        case .artists: libraryArtistsShelf
        }
    }

    /// Continuation batches for library card grids and artist lists
    static let libraryCardsContinuation =
        accountContext
        + "continuationContents(gridContinuation\(cardGrid),musicShelfContinuation\(cardShelf)),"
        + "onResponseReceivedActions.appendContinuationItemsAction.continuationItems(\(twoRow),\(cardRow),\(contItem))"

    /// Artist and song credits alone for `libraryArtists`, omitting thumbnails and durations
    static let libraryArtists: String = {
        let row =
            "musicResponsiveListItemRenderer("
            + "flexColumns.musicResponsiveListItemFlexColumnRenderer.text\(textNav),"
            + "\(rowBadges),playlistItemData.videoId,navigationEndpoint.\(browseEp),\(playNav).\(watchTrackEp))"
        let tile = "musicTwoRowItemRenderer(title\(textPlain),navigationEndpoint.\(browseEp))"
        return accountContext
            + "continuationContents("
            + "sectionListContinuation.contents(gridRenderer(\(contData),items(\(tile),\(contItem))),musicShelfRenderer(\(contData),contents.\(row))),"
            + "gridContinuation(\(contData),items(\(tile),\(contItem))),"
            + "musicShelfContinuation(\(contData),contents.\(row))),"
            + "onResponseReceivedActions.appendContinuationItemsAction.continuationItems(\(tile),\(row),\(contItem))"
    }()

    /// Liked music card (`VLLM`) cover and count without full track metadata
    static let likedMusicCard: String = {
        let header = "musicResponsiveHeaderRenderer(secondSubtitle\(textPlain),thumbnail\(thumbRenderer))"
        let detail = "musicDetailHeaderRenderer(secondSubtitle\(textPlain),thumbnail\(thumbRenderer))"
        let editable = "musicEditablePlaylistDetailHeaderRenderer.header(\(header),\(detail))"
        let row =
            "musicResponsiveListItemRenderer("
            + "playlistItemData.videoId,flexColumns.musicResponsiveListItemFlexColumnRenderer.text\(textPlain),\(rowBadges),"
            + "navigationEndpoint.browseEndpoint.browseId,\(playNav).watchEndpoint.videoId)"
        let pShelf = "(\(contData),contents(\(row),\(contItem)))"
        let mShelf = "(\(contData),contents.\(row))"
        return accountContext
            + "header(\(header),\(detail),\(editable)),"
            + "contents("
            + "twoColumnBrowseResultsRenderer("
            + "tabs.tabRenderer.content.sectionListRenderer.contents(\(header),\(editable)),"
            + "secondaryContents.sectionListRenderer.contents(musicPlaylistShelfRenderer\(pShelf),musicShelfRenderer\(mShelf))),"
            + "singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents("
            + "musicPlaylistShelfRenderer\(pShelf),musicShelfRenderer\(mShelf)))"
    }()

    /// Listening history shelves with each row's remove-from-history feedback token
    static let history =
        "\(accountContext)\(sectionContents).musicShelfRenderer.contents."
        + "\(makeRow(authenticated: true, browse: .checkOnly, menuItems: historyMenuItems))"

    private static func uploadsTabs(includeDeleteMenu: Bool) -> String {
        let row = includeDeleteMenu ? uploadRow : mixedPlaylistRow
        let shelves = "musicShelfRenderer(\(contData),contents.\(row)),gridRenderer\(cardGrid)"
        return "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer("
            + "selected,content.sectionListRenderer.contents(\(shelves),itemSectionRenderer.contents(\(shelves))))"
    }

    private static let uploadsWithDelete = "\(accountContext)\(uploadsTabs(includeDeleteMenu: true))"
    private static let uploadsWithoutDelete = "\(accountContext)\(uploadsTabs(includeDeleteMenu: false))"

    /// Library uploads tabs, keeping the delete confirmation entity only on uploaded songs
    static func uploads(includeDeleteMenu: Bool) -> String {
        includeDeleteMenu ? uploadsWithDelete : uploadsWithoutDelete
    }

    /// Uploaded artist page with its title header and deletable songs shelf
    static let uploadedArtist =
        "\(accountContext)header.musicHeaderRenderer.title\(textPlain),\(uploadsTabs(includeDeleteMenu: true))"

    // MARK: - Radio, Rating, Lyrics, Credits & Edits

    /// Channel switcher entries alone from `account/accounts_list`
    static let accountsList =
        "actions.getMultiPageMenuAction.menu.multiPageMenuRenderer.sections.accountSectionListRenderer.contents"
        + ".accountItemSectionRenderer.contents.accountItem("
        + "isDisabled,accountName\(textPlain),channelHandle\(textPlain),"
        + "accountPhoto.thumbnails(url,width),"
        + "serviceEndpoint.selectActiveIdentityEndpoint.supportedTokens.pageIdToken.pageId)"

    /// Like button status plus the Lyrics tab endpoint from `/next`, so `rating` warms the lyrics browse ID cache
    static let rating =
        "playerOverlays.playerOverlayRenderer.actions.likeButtonRenderer.likeStatus,"
        + "responseContext.serviceTrackingParams,"
        + watchNextTabsEndpoint

    private static let radioUnauthenticated = watchNextPanel(publicPanelItem)
    private static let radioAuthenticated = accountContext + watchNextPanel(accountPanelItem)

    /// Radio queue from `/next`, piggybacking the Lyrics tab endpoint and omitting sign-out tracking when signed out
    static func radio(authenticated: Bool) -> String {
        authenticated ? radioAuthenticated : radioUnauthenticated
    }

    /// The Lyrics and Related tabs' browse IDs alone from `/next`
    static let lyricsNext = watchNextTabsEndpoint

    /// The song's subtitle badges from `ANDROID_MUSIC /next`, where YouTube labels AI songs
    static let aiTag = "playerOverlays.playerOverlayRenderer.subtitleBadges.musicInlineBadgeRenderer(icon.iconType,label.runs.text)"

    /// Lyrics tab browse ID plus the queue item's length from `/next`
    static let lyricsNextWithLength = watchNextPanel(panelLength)

    /// Timed lyrics from `ANDROID_MUSIC /browse`, also capturing plain text or "not available" to avoid a second browse
    static let timedLyrics =
        "contents("
        + "elementRenderer.newElement.type.componentType.model.timedLyricsModel.lyricsData("
        + "sourceMessage,timedLyricsData(lyricLine,cueRange(startTimeMilliseconds,endTimeMilliseconds))),"
        + "\(plainLyricsBody))"

    /// Plain lyrics fallback from `WEB_REMIX /browse`
    static let plainLyrics = "contents(\(plainLyricsBody))"

    /// A song's Related tab, its shelves at the answer's root
    static let related = "contents.sectionListRenderer\(sectionList)"

    /// A video's caption tracks alone from `/player`
    static let captionTracks = "captions.playerCaptionsTracklistRenderer.captionTracks(baseUrl,languageCode,kind)"

    /// Song credits dialogue sections (`MPTC`)
    static let credits =
        "onResponseReceivedActions.openPopupAction.popup.dismissableDialogRenderer.sections"
        + ".dismissableDialogContentSectionRenderer(title\(textPlain),subtitle\(textPlain))"

    /// Account playlists list for "Save to playlist" (playlistAddToOptionRenderer has no `thumbnail` field)
    static let getAddToPlaylist =
        "responseContext.serviceTrackingParams,"
        + "contents.addToPlaylistRenderer.playlists.playlistAddToOptionRenderer("
        + "playlistId,title\(textPlain),containsSelectedVideos)"

    /// Signed-in write calls whose response body isn't read (like/dislike/removelike)
    static let signedInOnly = "responseContext.serviceTrackingParams"

    /// Newly created playlist ID alone
    static let createPlaylistResponse = "responseContext.serviceTrackingParams,playlistId"

    /// Write calls checked only for engagement-panel refusals
    static let editResponse = "responseContext.serviceTrackingParams,actions.showEngagementPanelEndpoint"

    /// `browse/edit_playlist` status and refusal actions without `playlistEditResults`
    static let editPlaylistResponse = "responseContext.serviceTrackingParams,status,actions"

    /// What a feedback token's post answers, for history removals and library toggles
    static let feedbackResponse = "responseContext.serviceTrackingParams,feedbackResponses.isProcessed"

    /// One part of a song from `music/get_queue`, plain or wrapped
    private static func queuedSong(_ part: String) -> String {
        "queueDatas.content(playlistPanelVideoRenderer.\(part),"
            + "playlistPanelVideoWrapperRenderer.primaryRenderer.playlistPanelVideoRenderer.\(part))"
    }

    /// A song's library toggle
    static let songLibrary = accountContext + queuedSong(
        "menu.menuRenderer.items.toggleMenuServiceItemRenderer(defaultIcon.iconType,isToggled,"
            + "defaultServiceEndpoint.feedbackEndpoint.feedbackToken,toggledServiceEndpoint.feedbackEndpoint.feedbackToken)"
    )

    /// A song's byline, which links its album
    static let songAlbum = queuedSong("longBylineText\(textBrowse)")
}
