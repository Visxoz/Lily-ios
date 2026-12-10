import Foundation

/// `X-Goog-FieldMask` filters that keep only the fields we read from InnerTube
enum FieldMasks {
    private static let twoRow =
        "musicTwoRowItemRenderer(title,subtitle,thumbnailRenderer,navigationEndpoint,subtitleBadges)"
    private static let listItem =
        "musicResponsiveListItemRenderer(flexColumns,fixedColumns,thumbnail,badges,playlistItemData,navigationEndpoint,overlay.musicItemThumbnailOverlayRenderer.content.musicPlayButtonRenderer.playNavigationEndpoint)"
    private static let multiRow =
        "musicMultiRowListItemRenderer(title,subtitle,secondTitle,thumbnail,onTap,playbackProgress)"
    private static let navButton =
        "musicNavigationButtonRenderer(buttonText,solid,clickCommand)"
    // musicNavigationButtonRenderer is only valid inside carousel and grid shelves, never musicShelfRenderer or immersive carousels
    private static let sectionList =
        "(continuations,contents("
        + "musicCarouselShelfRenderer(header,contents(\(twoRow),\(listItem),\(multiRow),\(navButton))),"
        + "musicImmersiveCarouselShelfRenderer(header,contents(\(twoRow),\(listItem))),"
        + "musicShelfRenderer(title,continuations,bottomEndpoint,contents(\(listItem),\(multiRow))),"
        + "gridRenderer(header,items(\(twoRow),\(navButton)))))"
    private static let playlistShelf =
        "(continuations,contents(\(listItem),\(multiRow),continuationItemRenderer.continuationEndpoint))"
    private static let musicShelf =
        "(continuations,contents(\(listItem),\(multiRow)))"
    private static let panelItem =
        "playlistPanelVideoRenderer(videoId,title,longBylineText,lengthText,thumbnail,badges,navigationEndpoint)"

    /// Single-column section-list browse pages and continuations, keeping visitor data and sign-out tracking
    static let browse =
        "responseContext(visitorData,serviceTrackingParams),"
        + "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer\(sectionList),"
        + "continuationContents.sectionListContinuation\(sectionList)"

    /// Playlist track lists and their continuations, without headers or menus
    static let playlistTracks =
        "responseContext(visitorData,serviceTrackingParams),"
        + "contents(twoColumnBrowseResultsRenderer.secondaryContents.sectionListRenderer.contents("
        + "musicPlaylistShelfRenderer\(playlistShelf),musicShelfRenderer\(musicShelf)),"
        + "singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer.contents("
        + "musicPlaylistShelfRenderer\(playlistShelf),musicShelfRenderer\(musicShelf))),"
        + "continuationContents(musicPlaylistShelfContinuation\(playlistShelf),musicShelfContinuation\(musicShelf)),"
        + "onResponseReceivedActions.appendContinuationItemsAction.continuationItems(\(listItem),\(multiRow),continuationItemRenderer.continuationEndpoint)"

    /// Like button status from `/next`
    static let rating =
        "playerOverlays.playerOverlayRenderer.actions.likeButtonRenderer.likeStatus,responseContext.serviceTrackingParams"

    /// Radio queue from `/next`, keeping visitor data and sign-out tracking
    static let radio =
        "responseContext(visitorData,serviceTrackingParams),"
        + "contents.singleColumnMusicWatchNextResultsRenderer.tabbedRenderer.watchNextTabbedResultsRenderer.tabs.tabRenderer.content.musicQueueRenderer.content.playlistPanelRenderer.contents("
        + "\(panelItem),playlistPanelVideoWrapperRenderer.primaryRenderer.\(panelItem))"
}
