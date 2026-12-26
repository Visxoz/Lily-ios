extension FieldMasks {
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
        + accountContext
        + watchNextTabsEndpoint

    private static let radios = AccountPair {
        context(authenticated: $0) + watchNextPanel(panelItem(authenticated: $0))
    }

    /// Radio queue from `/next`, piggybacking the Lyrics tab endpoint and omitting sign-out tracking when signed out
    static func radio(authenticated: Bool) -> String {
        radios[authenticated]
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
        accountContext
        + "contents.addToPlaylistRenderer.playlists.playlistAddToOptionRenderer("
        + "playlistId,title\(textPlain),containsSelectedVideos)"

    /// Signed-in write calls whose response body isn't read (like/dislike/removelike)
    static let signedInOnly = "responseContext.serviceTrackingParams"

    /// Newly created playlist ID alone
    static let createPlaylistResponse = "\(accountContext)playlistId"

    /// Write calls checked only for engagement-panel refusals
    static let editResponse = "\(accountContext)actions.showEngagementPanelEndpoint"

    /// `browse/edit_playlist` status and refusal actions without `playlistEditResults`
    static let editPlaylistResponse = "\(accountContext)status,actions"

    /// What a feedback token's post answers, for history removals and library toggles
    static let feedbackResponse = "\(accountContext)feedbackResponses.isProcessed"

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
