/// `X-Goog-FieldMask` filters that keep only the fields our parsers read from InnerTube
enum FieldMasks {
    static let textPlain = "(simpleText,runs.text)"

    // These tiny configs hold the page or video type. Repeating the full paths in a playlist
    // request adds over a kilobyte to the headers.
    static let browseEp = "browseEndpoint(browseId,browseEndpointContextSupportedConfigs)"
    static let routeEp = "browseEndpoint(browseId,params,browseEndpointContextSupportedConfigs)"
    static let watchEp = "watchEndpoint(videoId,playlistId,watchEndpointMusicSupportedConfigs)"
    static let watchTrackEp = "watchEndpoint(videoId,watchEndpointMusicSupportedConfigs)"
    static let watchPlaylistEp = "watchPlaylistEndpoint.playlistId"
    static let textBrowse = ".runs(text,navigationEndpoint.\(browseEp))"
    static let textNav = "(simpleText,runs(text,navigationEndpoint(\(browseEp),\(watchTrackEp))))"
    private static let homeTextNav = "(simpleText,runs(text,navigationEndpoint(\(browseEp),\(watchEp))))"
    private static let headerSearchTitle = "(simpleText,runs(text,navigationEndpoint(\(routeEp),searchEndpoint.query)))"
    private static let headerRouteTitle = "(simpleText,runs(text,navigationEndpoint.\(routeEp)))"
    static let thumbs = "thumbnail.thumbnails"
    static let thumbRenderer = "(musicThumbnailRenderer.\(thumbs),croppedSquareThumbnailRenderer.\(thumbs))"
    // nextRadioContinuationData is invalid on sectionList, musicShelf and grid continuations
    static let contData = "continuations.nextContinuationData.continuation"
    static let contItem =
        "continuationItemRenderer.continuationEndpoint(continuationCommand.token,commandExecutorCommand.commands.continuationCommand.token)"
    static let rowBadges = "badges(musicInlineBadgeRenderer.icon.iconType,liveBadgeRenderer)"
    static let sectionContents =
        "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents"
    static let playNav =
        "overlay.musicItemThumbnailOverlayRenderer.content.musicPlayButtonRenderer.playNavigationEndpoint"
    static let descriptionShelf = "description.musicDescriptionShelfRenderer.description\(textPlain)"
    static let facepile =
        "facepile.avatarStackViewModel(text.content,rendererContext.commandContext.onTap.innertubeCommand.\(browseEp))"
    static let saveButton =
        "toggleButtonRenderer(isToggled,defaultServiceEndpoint.likeEndpoint.status,toggledServiceEndpoint.likeEndpoint.status)"
    static let headerMenu =
        "menuRenderer(topLevelButtons.buttonRenderer.navigationEndpoint.watchPlaylistEndpoint.playlistId,"
        + "items.menuNavigationItemRenderer.navigationEndpoint.watchPlaylistEndpoint.playlistId)"
    static let responsiveCore =
        "title\(textPlain),subtitle\(textBrowse),straplineTextOne\(textBrowse),secondSubtitle\(textPlain),"
        + "\(descriptionShelf),thumbnail\(thumbRenderer)"
    static let detailCore =
        "title\(textPlain),subtitle\(textBrowse),secondSubtitle\(textPlain),description\(textPlain),thumbnail\(thumbRenderer)"

    static func twoRow(links: String) -> String {
        "musicTwoRowItemRenderer("
            + "title\(textPlain),subtitle\(textBrowse),thumbnailRenderer\(thumbRenderer),"
            + "navigationEndpoint(\(links)),subtitleBadges.musicInlineBadgeRenderer.icon.iconType)"
    }

    static let twoRow = twoRow(links: "\(browseEp),\(watchEp),\(watchPlaylistEp)")
    static let cardGrid = "(\(contData),items(\(twoRow),\(contItem)))"

    private static let likeButton = "topLevelButtons.likeButtonRenderer.likeStatus"
    private static let likeStatus = "menu.menuRenderer.\(likeButton)"

    enum RowBrowse {
        case full
        case checkOnly
        case none
    }

    static func makeRow(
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
    static let publicRow = makeRow(authenticated: false)
    static let accountRow = makeRow(authenticated: true)
    static let publicTrackRow = makeRow(authenticated: false, browse: .checkOnly)
    static let playlistRow = makeRow(authenticated: true, entries: true, browse: .checkOnly)
    private static let publicPlaylistRow = makeRow(authenticated: false, entries: true, browse: .checkOnly)
    static let mixedPlaylistRow = makeRow(authenticated: true, entries: true)
    // Signed-in Home reads watchEndpoint.playlistId on flexColumns to spot Song mixes
    private static let homeListItem = makeRow(authenticated: true, text: homeTextNav)

    static let multiRow =
        "musicMultiRowListItemRenderer("
        + "title\(textPlain),subtitle.runs.text,secondTitle\(textBrowse),"
        + "thumbnail\(thumbRenderer),onTap.watchEndpoint.videoId,"
        + "playbackProgress.musicPlaybackProgressRenderer.durationText.runs.text)"

    static let navButton =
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
    static let plainCarouselHeader = carouselHeader(avatar: false, search: false)

    // musicNavigationButtonRenderer is only valid inside carousel and grid shelves, never musicShelfRenderer or immersive carousels,
    // and immersive carousel header stays whole because it is small and uses its own header renderer
    static func makeSectionListShelves(row: String) -> String {
        let items = "\(row),\(multiRow)"
        return "musicCarouselShelfRenderer(header.\(browseCarouselHeader),contents(\(twoRow),\(items),\(navButton))),"
            + "musicImmersiveCarouselShelfRenderer(header,contents(\(twoRow),\(row))),"
            + "musicShelfRenderer(title\(textPlain),\(contData),bottomEndpoint(\(routeEp),searchEndpoint.query),contents(\(items))),"
            + "gridRenderer(header.gridHeaderRenderer.title\(textPlain),\(contData),items(\(twoRow),\(navButton),\(contItem)))"
    }

    static let sectionListShelves = makeSectionListShelves(row: publicRow)
    // Signed-in Home has no grids, nav buttons or inner shelf continuations, and only its Podcasts mood has episodes
    private static let homeSectionListShelves =
        "musicCarouselShelfRenderer(header.\(homeCarouselHeader),contents(\(twoRow),\(homeListItem),\(multiRow))),"
        + "musicImmersiveCarouselShelfRenderer(header,contents(\(twoRow),\(homeListItem))),"
        + "musicShelfRenderer(title\(textPlain),bottomEndpoint(\(routeEp),searchEndpoint.query),contents(\(homeListItem),\(multiRow)))"
    static let sectionList = "(\(contData),contents(\(sectionListShelves)))"
    static let homeSectionList = "(\(contData),contents(\(homeSectionListShelves)))"

    struct Rows {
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

    static let publicRows = Rows(publicRow)
    static let accountRows = Rows(playlistRow)
    static let mixedAccountRows = Rows(mixedPlaylistRow)
    static let publicPlaylist = Rows(publicPlaylistRow)

    static let videoIdRow =
        "musicResponsiveListItemRenderer(playlistItemData(videoId,playlistSetVideoId),\(playNav).watchEndpoint.videoId)"
    static let videoIdMultiRow = "musicMultiRowListItemRenderer.onTap.watchEndpoint.videoId"

    static let historyMenuItems =
        "items.menuServiceItemRenderer(icon.iconType,serviceEndpoint.feedbackEndpoint.feedbackToken)"
    static let uploadDeleteMenuItems =
        "items.menuNavigationItemRenderer.navigationEndpoint.confirmDialogEndpoint.content"
        + ".confirmDialogRenderer.confirmButton.buttonRenderer.command.musicDeletePrivatelyOwnedEntityCommand.entityId"
    static let creditsMenuItems =
        "items.menuNavigationItemRenderer.navigationEndpoint.browseEndpoint.browseId"
    static let uploadRow =
        makeRow(authenticated: true, entries: true, browse: .checkOnly, menuItems: uploadDeleteMenuItems)

    static func panelItem(authenticated: Bool) -> String {
        let like = authenticated ? ",\(likeStatus)" : ""
        return "playlistPanelVideoRenderer("
            + "videoId,title\(textPlain),longBylineText\(textBrowse),lengthText\(textPlain),"
            + "\(thumbs),badges.musicInlineBadgeRenderer.icon.iconType,"
            + "navigationEndpoint.watchEndpoint.watchEndpointMusicSupportedConfigs.watchEndpointMusicConfig.musicVideoType\(like))"
    }

    private static let publicPanelItem = panelItem(authenticated: false)
    static let panelLength = "playlistPanelVideoRenderer(videoId,lengthText\(textPlain))"
    static let jamTrack = "queueDatas.content(\(publicPanelItem),playlistPanelVideoWrapperRenderer.primaryRenderer.\(publicPanelItem))"
    private static let watchNextTab =
        "contents.singleColumnMusicWatchNextResultsRenderer.tabbedRenderer.watchNextTabbedResultsRenderer.tabs.tabRenderer"
    // Keeps `unselectable` so greyed-out tabs are skipped
    static let watchNextTabsEndpoint = "\(watchNextTab)(unselectable,endpoint.\(browseEp))"
    static let plainLyricsBody =
        "sectionListRenderer.contents.musicDescriptionShelfRenderer(description\(textPlain),footer\(textPlain)),messageRenderer"

    static func watchNextPanel(_ item: String) -> String {
        "\(watchNextTab)("
            + "unselectable,endpoint.\(browseEp),"
            + "content.musicQueueRenderer.content.playlistPanelRenderer.contents("
            + "\(item),playlistPanelVideoWrapperRenderer.primaryRenderer.\(item)))"
    }

    // InnerTube adds visitorData only on cold requests that lack a cached ID
    static let accountContext = "responseContext.serviceTrackingParams,"

    static func context(authenticated: Bool) -> String {
        authenticated ? accountContext : ""
    }

    /// A mask's signed-in and signed-out versions, built once
    struct AccountPair {
        private let signedIn: String
        private let signedOut: String

        init(_ make: (_ authenticated: Bool) -> String) {
            signedIn = make(true)
            signedOut = make(false)
        }

        subscript(authenticated: Bool) -> String { authenticated ? signedIn : signedOut }
    }
}
