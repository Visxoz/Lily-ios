extension FieldMasks {
    /// A signed-in Home mood's first page with its continuation token
    static let browse =
        "\(accountContext)contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer\(homeSectionList)"

    /// Signed-in Home's first page with the mood chips over it, a mood's own feed lists them unread, so takes `browse`
    static let homeFeed =
        String(browse.dropLast())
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

    private static let browsePages = AccountPair(makeBrowsePage)

    /// Generic browse / "More" pages such as New releases, Charts and artist discographies
    static func browsePage(authenticated: Bool) -> String {
        browsePages[authenticated]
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

    private static let nextBatches = AccountPair(makeNextBatch)

    /// Shelf and grid continuation batches from `/browse`
    static func nextBatch(authenticated: Bool) -> String {
        nextBatches[authenticated]
    }

    /// Grid-only continuation batches such as artist discographies (`MPAD`)
    static let gridContinuation =
        "continuationContents.gridContinuation\(cardGrid),"
        + "onResponseReceivedActions.appendContinuationItemsAction.continuationItems(\(twoRow),\(contItem))"
}
