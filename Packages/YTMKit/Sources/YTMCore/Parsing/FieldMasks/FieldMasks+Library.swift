extension FieldMasks {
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
        let responsive = "musicResponsiveHeaderRenderer(secondSubtitle\(textPlain),thumbnail\(thumbRenderer))"
        let detail = "musicDetailHeaderRenderer(secondSubtitle\(textPlain),thumbnail\(thumbRenderer))"
        let editable = "musicEditablePlaylistDetailHeaderRenderer.header(\(responsive),\(detail))"
        let row =
            "musicResponsiveListItemRenderer("
            + "playlistItemData.videoId,flexColumns.musicResponsiveListItemFlexColumnRenderer.text\(textPlain),\(rowBadges),"
            + "navigationEndpoint.browseEndpoint.browseId,\(playNav).watchEndpoint.videoId)"
        let shelves =
            "musicPlaylistShelfRenderer(\(contData),contents(\(row),\(contItem))),"
            + "musicShelfRenderer(\(contData),contents.\(row))"
        return accountContext
            + playlistLayouts(responsive: responsive, detail: detail, editable: editable, shelves: shelves)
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
}
