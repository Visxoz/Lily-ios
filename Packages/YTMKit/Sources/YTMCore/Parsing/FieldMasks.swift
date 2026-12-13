import Foundation

/// `X-Goog-FieldMask` filters that keep only the fields our parsers read from InnerTube
enum FieldMasks {
    // MARK: - Shared building blocks

    static let textPlain = "(simpleText,runs.text)"

    private static let browseEp =
        "browseEndpoint(browseId,params,browseEndpointContextSupportedConfigs.browseEndpointContextMusicConfig.pageType)"
    private static let watchEp =
        "watchEndpoint(videoId,playlistId,watchEndpointMusicSupportedConfigs.watchEndpointMusicConfig.musicVideoType)"
    private static let watchTrackEp =
        "watchEndpoint(videoId,watchEndpointMusicSupportedConfigs.watchEndpointMusicConfig.musicVideoType)"
    private static let watchPlaylistEp = "watchPlaylistEndpoint.playlistId"
    private static let textBrowse = "(simpleText,runs(text,navigationEndpoint.\(browseEp)))"
    private static let textNav = "(simpleText,runs(text,navigationEndpoint(\(browseEp),\(watchTrackEp))))"
    private static let homeTextNav = "(simpleText,runs(text,navigationEndpoint(\(browseEp),\(watchEp))))"
    private static let headerTitle = "(simpleText,runs(text,navigationEndpoint(\(browseEp),searchEndpoint.query)))"
    private static let thumbs = "thumbnail.thumbnails(url,width,height)"
    private static let thumbRenderer = "(musicThumbnailRenderer.\(thumbs),croppedSquareThumbnailRenderer.\(thumbs))"
    // nextRadioContinuationData is invalid on sectionList, musicShelf and grid continuations
    private static let contData = "continuations.nextContinuationData.continuation"
    private static let contItem =
        "continuationItemRenderer.continuationEndpoint(continuationCommand.token,commandExecutorCommand.commands.continuationCommand.token)"
    private static let rowBadges = "badges(musicInlineBadgeRenderer.icon.iconType,liveBadgeRenderer)"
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

    private static let twoRow =
        "musicTwoRowItemRenderer("
        + "title\(textPlain),subtitle\(textBrowse),thumbnailRenderer\(thumbRenderer),"
        + "navigationEndpoint(\(browseEp),\(watchEp),\(watchPlaylistEp)),"
        + "subtitleBadges.musicInlineBadgeRenderer.icon.iconType)"

    private static func listItemBase(text: String) -> String {
        "flexColumns.musicResponsiveListItemFlexColumnRenderer.text\(text),"
            + "fixedColumns.musicResponsiveListItemFixedColumnRenderer.text\(textPlain),"
            + "thumbnail\(thumbRenderer),\(rowBadges),playlistItemData(videoId,playlistSetVideoId),"
            + "navigationEndpoint.\(browseEp),\(playNav).\(watchTrackEp),\(likeStatus)"
    }

    // The account's like on each row, which only signed-in replies carry
    private static let likeStatus = "menu.menuRenderer.topLevelButtons.likeButtonRenderer.likeStatus"

    private static let listItem = "musicResponsiveListItemRenderer(\(listItemBase(text: textNav)))"
    // Signed-in Home reads watchEndpoint.playlistId on flexColumns to spot Song mixes
    private static let homeListItem = "musicResponsiveListItemRenderer(\(listItemBase(text: homeTextNav)))"

    private static func listItem(extra: String) -> String {
        "musicResponsiveListItemRenderer(\(listItemBase(text: textNav)),\(extra))"
    }

    private static let multiRow =
        "musicMultiRowListItemRenderer("
        + "title\(textPlain),subtitle\(textPlain),secondTitle\(textBrowse),"
        + "thumbnail\(thumbRenderer),onTap.watchEndpoint.videoId,"
        + "playbackProgress.musicPlaybackProgressRenderer.durationText\(textPlain))"

    private static let navButton =
        "musicNavigationButtonRenderer(buttonText\(textPlain),solid.leftStripeColor,clickCommand.browseEndpoint(browseId,params))"

    // musicImmersiveCarouselShelfBasicHeaderRenderer is only valid on immersive carousels, never plain carousels
    private static let carouselHeader =
        "musicCarouselShelfBasicHeaderRenderer("
        + "title\(headerTitle),thumbnail.musicThumbnailRenderer.\(thumbs),"
        + "moreContentButton.buttonRenderer.navigationEndpoint(\(browseEp),searchEndpoint.query))"

    // musicNavigationButtonRenderer is only valid inside carousel and grid shelves, never musicShelfRenderer or immersive carousels,
    // and immersive carousel header stays whole because it is small and uses its own header renderer
    private static func makeSectionListShelves(row: String) -> String {
        "musicCarouselShelfRenderer(header.\(carouselHeader),contents(\(twoRow),\(row),\(multiRow),\(navButton))),"
            + "musicImmersiveCarouselShelfRenderer(header,contents(\(twoRow),\(row))),"
            + "musicShelfRenderer(title\(textPlain),\(contData),bottomEndpoint(\(browseEp),searchEndpoint.query),contents(\(row),\(multiRow))),"
            + "gridRenderer(header.gridHeaderRenderer.title\(textPlain),\(contData),items(\(twoRow),\(navButton),\(contItem)))"
    }

    private static let sectionListShelves = makeSectionListShelves(row: listItem)
    private static let homeSectionListShelves = makeSectionListShelves(row: homeListItem)
    private static let sectionList = "(\(contData),contents(\(sectionListShelves)))"
    private static let homeSectionList = "(\(contData),contents(\(homeSectionListShelves)))"

    private static let playlistShelf = "(\(contData),contents(\(listItem),\(multiRow),\(contItem)))"
    private static let musicShelf = "(\(contData),contents(\(listItem),\(multiRow)))"

    private static let videoIdRow =
        "musicResponsiveListItemRenderer(playlistItemData(videoId,playlistSetVideoId),\(playNav).watchEndpoint.videoId)"
    private static let videoIdMultiRow = "musicMultiRowListItemRenderer.onTap.watchEndpoint.videoId"
    private static let videoIdPlaylistShelf = "(\(contData),contents(\(videoIdRow),\(videoIdMultiRow),\(contItem)))"
    private static let videoIdMusicShelf = "(\(contData),contents(\(videoIdRow),\(videoIdMultiRow)))"

    private static let historyMenu =
        "menu.menuRenderer.items.menuServiceItemRenderer(icon.iconType,serviceEndpoint.feedbackEndpoint.feedbackToken)"
    private static let uploadDeleteMenu =
        "menu.menuRenderer.items.menuNavigationItemRenderer.navigationEndpoint.confirmDialogEndpoint.content"
        + ".confirmDialogRenderer.confirmButton.buttonRenderer.command.musicDeletePrivatelyOwnedEntityCommand.entityId"

    private static let panelItem =
        "playlistPanelVideoRenderer("
        + "videoId,title\(textPlain),longBylineText\(textBrowse),lengthText\(textPlain),"
        + "\(thumbs),badges.musicInlineBadgeRenderer.icon.iconType,"
        + "navigationEndpoint.watchEndpoint.watchEndpointMusicSupportedConfigs.watchEndpointMusicConfig.musicVideoType,\(likeStatus))"
    private static let panelLength = "playlistPanelVideoRenderer(videoId,lengthText\(textPlain))"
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

    private static func context(authenticated: Bool) -> String {
        authenticated ? "responseContext(visitorData,serviceTrackingParams)" : "responseContext.visitorData"
    }

    // MARK: - Home, Explore & Browse

    private static func makeBrowse(authenticated: Bool) -> String {
        "\(context(authenticated: authenticated)),"
            + "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer"
            + (authenticated ? homeSectionList : sectionList)
    }

    private static let browseAuthenticated = makeBrowse(authenticated: true)
    private static let browseUnauthenticated = makeBrowse(authenticated: false)

    /// Single-column section-list first pages with their continuation token, omitting sign-out tracking when signed out
    static func browse(authenticated: Bool) -> String {
        authenticated ? browseAuthenticated : browseUnauthenticated
    }

    /// Signed-in Home's first page with the mood chips over it; a mood's own feed lists them unread, so takes `browse`
    static let homeFeed =
        String(browseAuthenticated.dropLast())
        + ",header.chipCloudRenderer.chips.chipCloudChipRenderer(text\(textPlain),navigationEndpoint.browseEndpoint(browseId,params)))"

    /// Signed-in Home's later pages, the only section-list continuations fetched with this shape
    static let homeContinuation =
        "\(context(authenticated: true)),continuationContents.sectionListContinuation\(homeSectionList)"

    /// Moods & genres grid chips alone
    static let moodsAndGenres =
        "responseContext.visitorData,"
        + "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents.gridRenderer.items.\(navButton)"

    /// Single genre page: title header plus playlist carousels and grids
    static let genrePage =
        "responseContext.visitorData,"
        + "header.musicHeaderRenderer.title\(textPlain),"
        + "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer\(sectionList)"

    private static func makeBrowsePage(authenticated: Bool) -> String {
        "\(context(authenticated: authenticated)),"
            + "header(musicHeaderRenderer.title\(textPlain),musicDetailHeaderRenderer.title\(textPlain),musicResponsiveHeaderRenderer.title\(textPlain)),"
            + "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer("
            + "\(contData),contents(\(sectionListShelves),musicPlaylistShelfRenderer\(playlistShelf)))"
    }

    private static let browsePageAuthenticated = makeBrowsePage(authenticated: true)
    private static let browsePageUnauthenticated = makeBrowsePage(authenticated: false)

    /// Generic browse / "More" pages such as New releases, Charts and artist discographies
    static func browsePage(authenticated: Bool) -> String {
        authenticated ? browsePageAuthenticated : browsePageUnauthenticated
    }

    private static func makeNextBatch(authenticated: Bool) -> String {
        "\(context(authenticated: authenticated)),"
            + "continuationContents("
            + "gridContinuation(\(contData),items(\(twoRow),\(navButton),\(contItem))),"
            + "musicShelfContinuation\(musicShelf),"
            + "musicPlaylistShelfContinuation\(playlistShelf)),"
            + "onResponseReceivedActions.appendContinuationItemsAction.continuationItems(\(twoRow),\(listItem),\(multiRow),\(contItem))"
    }

    private static let nextBatchAuthenticated = makeNextBatch(authenticated: true)
    private static let nextBatchUnauthenticated = makeNextBatch(authenticated: false)

    /// Shelf and grid continuation batches from `/browse`
    static func nextBatch(authenticated: Bool) -> String {
        authenticated ? nextBatchAuthenticated : nextBatchUnauthenticated
    }

    // MARK: - Playlists, Albums, Artists & Podcasts

    private static func trackListMask(
        authenticated: Bool, playlistShelf: String, musicShelf: String, appended: String
    ) -> String {
        "\(context(authenticated: authenticated)),"
            + "contents(twoColumnBrowseResultsRenderer.secondaryContents.sectionListRenderer.contents("
            + "musicPlaylistShelfRenderer\(playlistShelf),musicShelfRenderer\(musicShelf)),"
            + "singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents("
            + "musicPlaylistShelfRenderer\(playlistShelf),musicShelfRenderer\(musicShelf))),"
            + "continuationContents(musicPlaylistShelfContinuation\(playlistShelf),musicShelfContinuation\(musicShelf)),"
            + "onResponseReceivedActions.appendContinuationItemsAction.continuationItems(\(appended))"
    }

    private static func makePlaylistTracks(authenticated: Bool, includeDeleteMenu: Bool) -> String {
        let row = includeDeleteMenu ? listItem(extra: uploadDeleteMenu) : listItem
        let pShelf = "(\(contData),contents(\(row),\(multiRow),\(contItem)))"
        let mShelf = "(\(contData),contents(\(row),\(multiRow)))"
        return trackListMask(
            authenticated: authenticated, playlistShelf: pShelf, musicShelf: mShelf,
            appended: "\(row),\(multiRow),\(contItem)"
        )
    }

    private static let playlistTracksAuthenticated = makePlaylistTracks(authenticated: true, includeDeleteMenu: false)
    private static let playlistTracksUnauthenticated = makePlaylistTracks(authenticated: false, includeDeleteMenu: false)
    private static let playlistTracksAuthenticatedDelete = makePlaylistTracks(authenticated: true, includeDeleteMenu: true)
    private static let playlistTracksUnauthenticatedDelete = makePlaylistTracks(authenticated: false, includeDeleteMenu: true)

    /// Playlist track lists and their continuations, keeping delete entities only on uploads
    static func playlistTracks(authenticated: Bool, includeDeleteMenu: Bool = false) -> String {
        switch (authenticated, includeDeleteMenu) {
        case (true, false): playlistTracksAuthenticated
        case (false, false): playlistTracksUnauthenticated
        case (true, true): playlistTracksAuthenticatedDelete
        case (false, true): playlistTracksUnauthenticatedDelete
        }
    }

    private static let videoIdsOnlyAuthenticated = trackListMask(
        authenticated: true, playlistShelf: videoIdPlaylistShelf, musicShelf: videoIdMusicShelf,
        appended: "\(videoIdRow),\(videoIdMultiRow),\(contItem)"
    )
    private static let videoIdsOnlyUnauthenticated = trackListMask(
        authenticated: false, playlistShelf: videoIdPlaylistShelf, musicShelf: videoIdMusicShelf,
        appended: "\(videoIdRow),\(videoIdMultiRow),\(contItem)"
    )

    /// Minimal playlist video IDs and entry IDs for duplicate checking on `addMissing`
    static func videoIdsOnly(authenticated: Bool) -> String {
        authenticated ? videoIdsOnlyAuthenticated : videoIdsOnlyUnauthenticated
    }

    private static func makePlaylistPage(authenticated: Bool) -> String {
        let buttons = authenticated ? ",buttons.\(saveButton)" : ""
        let responsive = "musicResponsiveHeaderRenderer(\(responsiveCore),\(facepile)\(buttons))"
        let detail = "musicDetailHeaderRenderer(\(detailCore))"
        let editable = "musicEditablePlaylistDetailHeaderRenderer(editHeader.musicPlaylistEditHeaderRenderer.privacy,header(\(responsive),\(detail)))"
        return "\(context(authenticated: authenticated)),"
            + "header(\(responsive),\(detail),\(editable)),"
            + "contents("
            + "twoColumnBrowseResultsRenderer("
            + "tabs.tabRenderer.content.sectionListRenderer.contents(\(responsive),\(editable)),"
            + "secondaryContents.sectionListRenderer.contents(musicPlaylistShelfRenderer\(playlistShelf),musicShelfRenderer\(musicShelf))),"
            + "singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents("
            + "musicPlaylistShelfRenderer\(playlistShelf),musicShelfRenderer\(musicShelf)))"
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
        let row = isUpload ? listItem(extra: "index\(textPlain),\(uploadDeleteMenu)") : listItem(extra: "index\(textPlain)")
        let versions = "musicCarouselShelfRenderer(header.musicCarouselShelfBasicHeaderRenderer.title\(textPlain),contents.\(twoRow))"
        return "\(context(authenticated: authenticated)),"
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

    private static func makeArtist(authenticated: Bool) -> String {
        let immersiveHeader =
            "musicImmersiveHeaderRenderer("
            + "title\(textPlain),description\(textPlain),thumbnail.musicThumbnailRenderer.\(thumbs),"
            + "shareEndpoint.shareEntityEndpoint.serializedShareEntity,"
            + "subscriptionButton.subscribeButtonRenderer(subscriberCountText\(textPlain),subscribed,channelId),"
            + "startRadioButton.buttonRenderer.navigationEndpoint(watchEndpoint.playlistId,\(watchPlaylistEp)))"
        // musicVisualHeaderRenderer is rare and small, keeping it whole avoids schema drift on channel pages
        return "\(context(authenticated: authenticated)),"
            + "header(\(immersiveHeader),musicVisualHeaderRenderer),"
            + "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents("
            + "musicShelfRenderer(title\(textPlain),bottomEndpoint.\(browseEp),contents.\(listItem)),"
            + "musicCarouselShelfRenderer(header.musicCarouselShelfBasicHeaderRenderer("
            + "title\(textPlain),moreContentButton.buttonRenderer.navigationEndpoint.\(browseEp)),contents(\(twoRow),\(listItem))))"
    }

    private static let artistAuthenticated = makeArtist(authenticated: true)
    private static let artistUnauthenticated = makeArtist(authenticated: false)

    /// Artist page with header, top songs and release/related carousels
    static func artist(authenticated: Bool) -> String {
        authenticated ? artistAuthenticated : artistUnauthenticated
    }

    /// Artist releases alone for Release Radar, skipping top songs, bio, banner and radio buttons
    static let artistReleases =
        "responseContext.visitorData,"
        + "header(musicImmersiveHeaderRenderer(title\(textPlain),shareEndpoint.shareEntityEndpoint.serializedShareEntity),"
        + "musicVisualHeaderRenderer(title\(textPlain))),"
        + "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents"
        + ".musicCarouselShelfRenderer(header.musicCarouselShelfBasicHeaderRenderer("
        + "title\(textPlain),moreContentButton.buttonRenderer.navigationEndpoint.\(browseEp)),contents.\(twoRow))"

    /// Artist discography grid (`MPAD`) for full album/single lists
    static let artistDiscography =
        "responseContext.visitorData,"
        + "header.musicHeaderRenderer.title\(textPlain),"
        + "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents"
        + ".gridRenderer(\(contData),items(\(twoRow),\(contItem)))"

    private static func makePodcastHeader(authenticated: Bool) -> String {
        let buttons = authenticated ? ",buttons.\(saveButton)" : ""
        let responsive =
            "musicResponsiveHeaderRenderer(title\(textPlain),straplineTextOne\(textPlain),\(descriptionShelf),thumbnail\(thumbRenderer)\(buttons))"
        let detail = "musicDetailHeaderRenderer(title\(textPlain),description\(textPlain),thumbnail\(thumbRenderer))"
        return "\(context(authenticated: authenticated)),"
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
        "responseContext.visitorData,"
        + "contents.tabbedSearchResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents.musicCardShelfRenderer("
        + "title\(textPlain),subtitle\(textBrowse),thumbnail\(thumbRenderer),onTap.\(browseEp))"

    private static func makeSearchFiltered(authenticated: Bool) -> String {
        context(authenticated: authenticated)
            + ",contents.tabbedSearchResultsRenderer.tabs.tabRenderer(selected,content.sectionListRenderer.contents"
            + ".musicShelfRenderer(title\(textPlain),\(contData),contents(\(listItem),\(multiRow))))"
    }

    private static let searchFilteredAuthenticated = makeSearchFiltered(authenticated: true)
    private static let searchFilteredUnauthenticated = makeSearchFiltered(authenticated: false)

    /// Filtered search shelf for one `SearchKind`
    static func searchFiltered(authenticated: Bool) -> String {
        authenticated ? searchFilteredAuthenticated : searchFilteredUnauthenticated
    }

    /// Continuation batch for `/search` (SearchResponse has no onResponseReceivedActions)
    static let searchContinuation =
        "responseContext.visitorData,"
        + "continuationContents.musicShelfContinuation(\(contData),contents(\(listItem),\(multiRow)))"

    /// Search autocomplete strings alone
    static let searchSuggestions =
        "contents.searchSuggestionsSectionRenderer.contents.searchSuggestionRenderer.suggestion\(textPlain)"

    // MARK: - Library, History & Uploads

    /// Library list continuation batches (playlists, albums, artists, songs, podcasts)
    static let libraryShelf =
        "\(context(authenticated: true)),"
        + "continuationContents("
        + "sectionListContinuation.contents(gridRenderer(\(contData),items(\(twoRow),\(contItem))),musicShelfRenderer\(musicShelf)),"
        + "gridContinuation(\(contData),items(\(twoRow),\(contItem))),"
        + "musicShelfContinuation\(musicShelf))"

    /// Artist and song credits alone for `libraryArtists`, omitting thumbnails and durations
    static let libraryArtists: String = {
        let row =
            "musicResponsiveListItemRenderer("
            + "flexColumns.musicResponsiveListItemFlexColumnRenderer.text\(textNav),"
            + "\(rowBadges),playlistItemData.videoId,navigationEndpoint.\(browseEp),\(playNav).\(watchTrackEp))"
        let tile = "musicTwoRowItemRenderer(title\(textPlain),navigationEndpoint.\(browseEp))"
        return "\(context(authenticated: true)),"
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
        return "\(context(authenticated: true)),"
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
        "\(context(authenticated: true)),"
        + "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents"
        + ".musicShelfRenderer.contents.\(listItem(extra: historyMenu))"

    private static func uploadsTabs(includeDeleteMenu: Bool) -> String {
        let row = includeDeleteMenu ? listItem(extra: uploadDeleteMenu) : listItem
        let shelves = "musicShelfRenderer(\(contData),contents.\(row)),gridRenderer(\(contData),items(\(twoRow),\(contItem)))"
        return "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer("
            + "selected,content.sectionListRenderer.contents(\(shelves),itemSectionRenderer.contents(\(shelves))))"
    }

    private static let uploadsWithDelete = "\(context(authenticated: true)),\(uploadsTabs(includeDeleteMenu: true))"
    private static let uploadsWithoutDelete = "\(context(authenticated: true)),\(uploadsTabs(includeDeleteMenu: false))"

    /// Library uploads tabs, keeping the delete confirmation entity only on uploaded songs
    static func uploads(includeDeleteMenu: Bool) -> String {
        includeDeleteMenu ? uploadsWithDelete : uploadsWithoutDelete
    }

    /// Uploaded artist page with its title header and deletable songs shelf
    static let uploadedArtist =
        "\(context(authenticated: true)),header.musicHeaderRenderer.title\(textPlain),\(uploadsTabs(includeDeleteMenu: true))"

    // MARK: - Radio, Rating, Lyrics, Credits & Edits

    /// Like button status plus the Lyrics tab endpoint from `/next`, so `rating` warms the lyrics browse ID cache
    static let rating =
        "playerOverlays.playerOverlayRenderer.actions.likeButtonRenderer.likeStatus,"
        + "responseContext.serviceTrackingParams,"
        + watchNextTabsEndpoint

    private static let radioAuthenticated = "\(context(authenticated: true)),\(watchNextPanel(panelItem))"
    private static let radioUnauthenticated = "\(context(authenticated: false)),\(watchNextPanel(panelItem))"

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

    /// Song credits dialog sections (`MPTC`)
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
    static let editResponse = "responseContext.serviceTrackingParams,actions"

    /// `browse/edit_playlist` status and refusal actions without `playlistEditResults`
    static let editPlaylistResponse = "responseContext.serviceTrackingParams,status,actions"

    /// What a feedback token's post answers, for history removals and library toggles
    static let feedbackResponse = "responseContext.serviceTrackingParams,feedbackResponses.isProcessed"

    private static let libraryToggle =
        "playlistPanelVideoRenderer.menu.menuRenderer.items.toggleMenuServiceItemRenderer(defaultIcon.iconType,isToggled,"
        + "defaultServiceEndpoint.feedbackEndpoint.feedbackToken,toggledServiceEndpoint.feedbackEndpoint.feedbackToken)"

    /// A song's library toggle from `music/get_queue`, plain or wrapped
    static let songLibrary =
        "responseContext.serviceTrackingParams,queueDatas.content(\(libraryToggle),"
        + "playlistPanelVideoWrapperRenderer.primaryRenderer.\(libraryToggle))"
}
