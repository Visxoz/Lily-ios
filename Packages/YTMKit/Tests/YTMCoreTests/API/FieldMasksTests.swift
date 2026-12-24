import Foundation
import Testing
@testable import YTMCore

@Suite struct FieldMasksTests {
    private static let allMasks: [(name: String, mask: String)] = [
        ("browse", FieldMasks.browse),
        ("homeContinuation", FieldMasks.homeContinuation),
        ("homeFeed", FieldMasks.homeFeed),
        ("moodsAndGenres", FieldMasks.moodsAndGenres),
        ("genrePage", FieldMasks.genrePage),
        ("browsePage(auth)", FieldMasks.browsePage(authenticated: true)),
        ("browsePage(anon)", FieldMasks.browsePage(authenticated: false)),
        ("nextBatch(auth)", FieldMasks.nextBatch(authenticated: true)),
        ("nextBatch(anon)", FieldMasks.nextBatch(authenticated: false)),
        ("gridContinuation", FieldMasks.gridContinuation),
        ("playlistTracks(auth)", FieldMasks.playlistTracks(authenticated: true)),
        ("playlistTracks(anon)", FieldMasks.playlistTracks(authenticated: false)),
        ("playlistContinuation(auth)", FieldMasks.playlistContinuation(authenticated: true)),
        ("playlistContinuation(auth,delete)", FieldMasks.playlistContinuation(authenticated: true, includeDeleteMenu: true)),
        ("playlistContinuation(anon)", FieldMasks.playlistContinuation(authenticated: false)),
        ("videoIdsContinuation(auth)", FieldMasks.videoIdsContinuation(authenticated: true)),
        ("videoIdsContinuation(anon)", FieldMasks.videoIdsContinuation(authenticated: false)),
        ("videoIdsOnly(auth)", FieldMasks.videoIdsOnly(authenticated: true)),
        ("videoIdsOnly(anon)", FieldMasks.videoIdsOnly(authenticated: false)),
        ("playlistStamp(auth)", FieldMasks.playlistStamp(authenticated: true)),
        ("playlistStamp(anon)", FieldMasks.playlistStamp(authenticated: false)),
        ("playlistPage(auth)", FieldMasks.playlistPage(authenticated: true)),
        ("playlistPage(anon)", FieldMasks.playlistPage(authenticated: false)),
        ("album(auth,normal)", FieldMasks.album(authenticated: true, isUpload: false)),
        ("album(anon,normal)", FieldMasks.album(authenticated: false, isUpload: false)),
        ("album(auth,upload)", FieldMasks.album(authenticated: true, isUpload: true)),
        ("album(anon,upload)", FieldMasks.album(authenticated: false, isUpload: true)),
        ("radarAlbum", FieldMasks.radarAlbum),
        ("artist(auth)", FieldMasks.artist(authenticated: true)),
        ("artist(anon)", FieldMasks.artist(authenticated: false)),
        ("artistSongs(auth)", FieldMasks.artistSongs(authenticated: true)),
        ("artistSongs(anon)", FieldMasks.artistSongs(authenticated: false)),
        ("artistReleases", FieldMasks.artistReleases),
        ("artistThumbnail", FieldMasks.artistThumbnail),
        ("artistDiscography", FieldMasks.artistDiscography),
        ("podcastHeader(auth)", FieldMasks.podcastHeader(authenticated: true)),
        ("podcastHeader(anon)", FieldMasks.podcastHeader(authenticated: false)),
        ("searchTopResult", FieldMasks.searchTopResult),
        ("searchFiltered(auth)", FieldMasks.search(.library)),
        ("search(songs)", FieldMasks.search(.songs)),
        ("search(cards)", FieldMasks.search(.artists)),
        ("search(episodes)", FieldMasks.search(.episodes)),
        ("charts", FieldMasks.charts),
        ("exploreHome", FieldMasks.exploreHome),
        ("releaseTiles", FieldMasks.releaseTiles),
        ("searchContinuation", FieldMasks.searchContinuation),
        ("searchSuggestions", FieldMasks.searchSuggestions),
        ("libraryShelf(playlists)", FieldMasks.libraryShelf(.playlists)),
        ("libraryShelf(albums)", FieldMasks.libraryShelf(.albums)),
        ("libraryShelf(podcasts)", FieldMasks.libraryShelf(.podcasts)),
        ("libraryShelf(songs)", FieldMasks.libraryShelf(.songs)),
        ("libraryShelf(artists)", FieldMasks.libraryShelf(.artists)),
        ("libraryCardsContinuation", FieldMasks.libraryCardsContinuation),
        ("libraryArtists", FieldMasks.libraryArtists),
        ("likedMusicCard", FieldMasks.likedMusicCard),
        ("history", FieldMasks.history),
        ("uploads(delete)", FieldMasks.uploads(includeDeleteMenu: true)),
        ("uploads(plain)", FieldMasks.uploads(includeDeleteMenu: false)),
        ("uploadedArtist", FieldMasks.uploadedArtist),
        ("accountsList", FieldMasks.accountsList),
        ("rating", FieldMasks.rating),
        ("radio(auth)", FieldMasks.radio(authenticated: true)),
        ("radio(anon)", FieldMasks.radio(authenticated: false)),
        ("jamTrack", FieldMasks.jamTrack),
        ("lyricsNext", FieldMasks.lyricsNext),
        ("aiTag", FieldMasks.aiTag),
        ("lyricsNextWithLength", FieldMasks.lyricsNextWithLength),
        ("timedLyrics", FieldMasks.timedLyrics),
        ("plainLyrics", FieldMasks.plainLyrics),
        ("captionTracks", FieldMasks.captionTracks),
        ("related", FieldMasks.related),
        ("credits", FieldMasks.credits),
        ("getAddToPlaylist", FieldMasks.getAddToPlaylist),
        ("signedInOnly", FieldMasks.signedInOnly),
        ("createPlaylistResponse", FieldMasks.createPlaylistResponse),
        ("editResponse", FieldMasks.editResponse),
        ("editPlaylistResponse", FieldMasks.editPlaylistResponse),
        ("feedbackResponse", FieldMasks.feedbackResponse),
        ("songLibrary", FieldMasks.songLibrary),
        ("songAlbum", FieldMasks.songAlbum),
        ("player(plain)", PlayerResponse.plainFieldMask),
        ("player(sabr)", PlayerResponse.sabrFieldMask),
        ("player(premiumFormat)", PlayerResponse.premiumFormatMask),
        ("player(premium)", PlayerResponse.premiumFieldMask),
        ("player(loudness)", PlayerResponse.loudnessFieldMask),
        ("playReport", PlayReport.fieldMask),
    ]

    /// Extracts every balanced `(...)` body immediately following `prefix`
    private static func bodies(after prefix: String, in mask: String) -> [String] {
        var result: [String] = []
        var searchStart = mask.startIndex
        while let match = mask.range(of: prefix, range: searchStart..<mask.endIndex) {
            var depth = 1
            var cursor = match.upperBound
            while cursor < mask.endIndex, depth > 0 {
                if mask[cursor] == "(" { depth += 1 } else if mask[cursor] == ")" { depth -= 1 }
                if depth > 0 { cursor = mask.index(after: cursor) }
            }
            if depth == 0 { result.append(String(mask[match.upperBound..<cursor])) }
            searchStart = match.upperBound
        }
        return result
    }

    @Test func everyMaskRespectsInnerTubeProtobufSchemaRules() {
        for (name, mask) in Self.allMasks {
            #expect(!mask.isEmpty, "\(name) should not be empty")
            #expect(!mask.hasPrefix(",") && !mask.hasSuffix(",") && !mask.contains(",,"), "\(name) has an empty path")
            #expect(!mask.contains(".("), "\(name) has illegal dot before parenthesis")
            #expect(!mask.contains("nextRadioContinuationData"), "\(name) uses invalid nextRadioContinuationData")
            var depth = 0
            for ch in mask {
                if ch == "(" { depth += 1 } else if ch == ")" { depth -= 1 }
                #expect(depth >= 0, "\(name) has unmatched closing parenthesis")
            }
            #expect(depth == 0, "\(name) has unclosed parenthesis")

            for body in Self.bodies(after: "musicShelfRenderer(", in: mask) {
                #expect(!body.contains("musicNavigationButtonRenderer"), "\(name) puts nav buttons inside musicShelfRenderer")
                #expect(!body.contains("continuationItemRenderer"), "\(name) puts continuationItemRenderer inside musicShelfRenderer")
            }
            for body in Self.bodies(after: "musicShelfContinuation(", in: mask) {
                #expect(!body.contains("continuationItemRenderer"), "\(name) puts continuationItemRenderer inside musicShelfContinuation")
            }
            for body in Self.bodies(after: "musicImmersiveCarouselShelfRenderer(", in: mask) {
                #expect(!body.contains("musicNavigationButtonRenderer"), "\(name) puts nav buttons inside immersive carousel")
            }
            for body in Self.bodies(after: "musicCarouselShelfRenderer(", in: mask) {
                #expect(!body.contains("musicImmersiveCarouselShelfBasicHeaderRenderer"), "\(name) puts immersive header inside plain carousel")
            }
            for body in Self.bodies(after: "musicResponsiveHeaderRenderer(", in: mask) {
                #expect(!body.contains(",menu") && !body.hasPrefix("menu"), "\(name) puts menu directly on musicResponsiveHeaderRenderer")
            }
            for body in Self.bodies(after: "playlistAddToOptionRenderer(", in: mask) {
                #expect(!body.contains("thumbnail."), "\(name) puts invalid thumbnail on playlistAddToOptionRenderer")
            }
        }
    }

    @Test func unauthenticatedMasksOmitServiceTrackingParams() {
        for mask in [
            FieldMasks.moodsAndGenres,
            FieldMasks.genrePage,
            FieldMasks.browsePage(authenticated: false),
            FieldMasks.nextBatch(authenticated: false),
            FieldMasks.gridContinuation,
            FieldMasks.playlistTracks(authenticated: false),
            FieldMasks.playlistContinuation(authenticated: false),
            FieldMasks.videoIdsOnly(authenticated: false),
            FieldMasks.playlistStamp(authenticated: false),
            FieldMasks.videoIdsContinuation(authenticated: false),
            FieldMasks.playlistPage(authenticated: false),
            FieldMasks.album(authenticated: false, isUpload: false),
            FieldMasks.radarAlbum,
            FieldMasks.artist(authenticated: false),
            FieldMasks.artistSongs(authenticated: false),
            FieldMasks.artistReleases,
            FieldMasks.artistThumbnail,
            FieldMasks.artistDiscography,
            FieldMasks.podcastHeader(authenticated: false),
            FieldMasks.radio(authenticated: false),
            FieldMasks.jamTrack,
            FieldMasks.accountsList,
            FieldMasks.searchTopResult,
            FieldMasks.search(.songs), FieldMasks.search(.albums), FieldMasks.search(.episodes),
            FieldMasks.charts, FieldMasks.exploreHome, FieldMasks.releaseTiles,
            FieldMasks.searchContinuation,
            FieldMasks.searchSuggestions,
            FieldMasks.lyricsNext,
            FieldMasks.aiTag,
            FieldMasks.lyricsNextWithLength,
            FieldMasks.timedLyrics,
            FieldMasks.plainLyrics,
            FieldMasks.related,
            FieldMasks.credits,
        ] {
            #expect(!mask.contains("serviceTrackingParams"))
        }
        for (name, mask) in Self.allMasks {
            #expect(!mask.contains("visitorData"), "\(name) should leave visitorData for cold requests")
        }
        #expect(FieldMasks.browse.hasPrefix("responseContext.serviceTrackingParams,"))
        #expect(FieldMasks.radio(authenticated: true).hasPrefix("responseContext.serviceTrackingParams,"))
        #expect(FieldMasks.search(.library).hasPrefix("responseContext.serviceTrackingParams,"))
        #expect(FieldMasks.search(.songs).contains("tabs.tabRenderer(selected,content."))
    }

    @Test func artistPlaybackKeepsTheVideosAndOmitsTheBiography() {
        for signedIn in [true, false] {
            let mask = FieldMasks.artistSongs(authenticated: signedIn)
            #expect(mask.contains("serializedShareEntity") && mask.contains("musicShelfRenderer"))
            #expect(mask.contains("musicCarouselShelfRenderer") && mask.contains("musicTwoRowItemRenderer"))
            #expect(mask.contains("watchEndpoint(videoId,playlistId,"))
            #expect(mask.contains("serviceTrackingParams") == signedIn)
            #expect(!mask.contains("subscriptionButton") && !mask.contains("description"))
            #expect(mask.utf8.count < FieldMasks.artist(authenticated: signedIn).utf8.count)
        }
    }

    @Test func publicShelvesStayWithinTheFieldsTheyRead() {
        for kind in [SearchKind.albums, .artists, .playlists] {
            let mask = FieldMasks.search(kind)
            #expect(mask.contains("navigationEndpoint.browseEndpoint"))
            #expect(!mask.contains("watchEndpoint"))
            #expect(!mask.contains("fixedColumns"))
        }
        #expect(!FieldMasks.exploreHome.contains("musicMultiRowListItemRenderer"))
        #expect(!FieldMasks.releaseTiles.contains("musicResponsiveListItemRenderer"))
        #expect(FieldMasks.charts.contains("musicPlaylistShelfRenderer"))
        #expect(FieldMasks.search(.episodes).contains("musicMultiRowListItemRenderer"))
        #expect(!FieldMasks.search(.videos).contains("musicMultiRowListItemRenderer"))
    }

    @Test func searchMasksOmitBrowseOnlyActionsAndRatingHarvestsLyricsTab() {
        for mask in [
            FieldMasks.searchTopResult, FieldMasks.search(.songs), FieldMasks.search(.library),
            FieldMasks.searchContinuation, FieldMasks.searchSuggestions,
        ] {
            #expect(!mask.contains("onResponseReceivedActions"))
        }
        #expect(FieldMasks.rating.contains("playerOverlays.playerOverlayRenderer.actions.likeButtonRenderer.likeStatus"))
        #expect(FieldMasks.rating.contains("responseContext.serviceTrackingParams"))
        #expect(FieldMasks.rating.contains("watchNextTabbedResultsRenderer.tabs.tabRenderer(unselectable,endpoint.browseEndpoint"))
        #expect(FieldMasks.radio(authenticated: false).contains("tabs.tabRenderer(unselectable,endpoint.browseEndpoint"))
        #expect(FieldMasks.lyricsNextWithLength.contains("tabs.tabRenderer(unselectable,endpoint.browseEndpoint"))
        #expect(!FieldMasks.album(authenticated: true, isUpload: false).contains("musicDeletePrivatelyOwnedEntityCommand"))
        #expect(FieldMasks.album(authenticated: true, isUpload: true).contains("musicDeletePrivatelyOwnedEntityCommand"))
        #expect(!FieldMasks.uploads(includeDeleteMenu: false).contains("musicDeletePrivatelyOwnedEntityCommand"))
        #expect(FieldMasks.uploads(includeDeleteMenu: true).contains("musicDeletePrivatelyOwnedEntityCommand"))
        #expect(!FieldMasks.playlistTracks(authenticated: true).contains("musicDeletePrivatelyOwnedEntityCommand"))
        #expect(FieldMasks.playlistContinuation(authenticated: true, includeDeleteMenu: true).contains("musicDeletePrivatelyOwnedEntityCommand"))
        #expect(FieldMasks.radarAlbum.contains("singleColumnBrowseResultsRenderer"))
        #expect(FieldMasks.browsePage(authenticated: false).contains("musicResponsiveHeaderRenderer.title(simpleText,runs.text)"))
        for mask in [
            FieldMasks.nextBatch(authenticated: true), FieldMasks.gridContinuation,
            FieldMasks.libraryShelf(.albums), FieldMasks.libraryShelf(.artists),
            FieldMasks.libraryCardsContinuation, FieldMasks.libraryArtists,
        ] {
            let grids = Self.bodies(after: "gridContinuation(", in: mask)
            #expect(!grids.isEmpty && grids.allSatisfy { $0.contains("continuationItemRenderer.continuationEndpoint(") })
        }
        #expect(FieldMasks.editResponse == "responseContext.serviceTrackingParams,actions.showEngagementPanelEndpoint")
        #expect(FieldMasks.accountsList.contains("accountItem(isDisabled,accountName"))
        #expect(FieldMasks.accountsList.contains("pageIdToken.pageId"))
    }

    @Test func masksPruneUnreadWatchParamsAndKeepPlaylistIdOnlyWhereNeeded() {
        for (name, mask) in Self.allMasks {
            for body in Self.bodies(after: "watchEndpoint(", in: mask) {
                #expect(!body.contains("params"), "\(name) asks for unread watchEndpoint.params")
            }
            for body in Self.bodies(after: "watchPlaylistEndpoint(", in: mask) {
                #expect(!body.contains("params"), "\(name) asks for unread watchPlaylistEndpoint.params")
            }
            #expect(!mask.contains("playNavigationEndpoint.watchEndpoint(videoId,playlistId"), "\(name) asks for playlistId on playNav")
        }
        // Signed-in Home keeps watchEndpoint.playlistId on flexColumns for HomeFeed.isSongMixes
        for mask in [FieldMasks.browse, FieldMasks.homeFeed, FieldMasks.homeContinuation] {
            let homeRows = Self.bodies(after: "musicResponsiveListItemRenderer(", in: mask)
            #expect(!homeRows.isEmpty && homeRows.allSatisfy { $0.contains("watchEndpoint(videoId,playlistId,") })
        }
        // Non-Home rows omit watchEndpoint.playlistId completely
        for mask in [
            FieldMasks.genrePage,
            FieldMasks.playlistTracks(authenticated: true),
            FieldMasks.search(.songs),
            FieldMasks.libraryArtists,
        ] {
            let rows = Self.bodies(after: "musicResponsiveListItemRenderer(", in: mask)
            #expect(!rows.isEmpty && rows.allSatisfy { !$0.contains("playlistId") })
        }
        // Top result reads only plain title and browseEndpoint onTap
        #expect(FieldMasks.searchTopResult.contains("musicCardShelfRenderer(title(simpleText,runs.text),"))
        #expect(FieldMasks.searchTopResult.contains(",onTap.browseEndpoint("))
        #expect(!FieldMasks.searchTopResult.contains("watchEndpoint"))
        #expect(!FieldMasks.searchTopResult.contains("watchPlaylistEndpoint"))
        // Artist radio button reads only playlistId from either endpoint
        #expect(FieldMasks.artist(authenticated: false).contains("startRadioButton.buttonRenderer.navigationEndpoint(watchEndpoint.playlistId,watchPlaylistEndpoint.playlistId)"))
    }

    @Test func browseFirstPagesAndHomeContinuationsEachSendOnlyTheirOwnShape() {
        let firstPage = "contents.singleColumnBrowseResultsRenderer.tabs.tabRenderer.content.sectionListRenderer(continuations.nextContinuationData.continuation,"
        for page in [FieldMasks.browse, FieldMasks.genrePage] {
            #expect(page.contains(firstPage), "a first page keeps its shelves and the token to the next")
            #expect(!page.contains("continuationContents"))
            #expect(page.components(separatedBy: "musicCarouselShelfRenderer(").count == 2, "one shelf list, not two")
        }
        #expect(FieldMasks.genrePage.contains("musicShelfRenderer(") && FieldMasks.genrePage.contains("gridRenderer("))
        // Plain Home's first page is the signed-in one with the mood chips over it
        let home = FieldMasks.homeFeed
        #expect(home.hasPrefix(FieldMasks.browse.dropLast()), "the same shelves and token")
        #expect(home.hasSuffix(
            ",header.chipCloudRenderer.chips.chipCloudChipRenderer(text(simpleText,runs.text),navigationEndpoint.browseEndpoint(browseId,params)))"
        ))
        #expect(!FieldMasks.browse.contains("chipCloudRenderer"), "a mood's feed leaves its chips unread")
        let continuation = FieldMasks.homeContinuation
        #expect(continuation.hasPrefix("responseContext.serviceTrackingParams,"))
        #expect(continuation.contains("continuationContents.sectionListContinuation(continuations.nextContinuationData.continuation,"))
        #expect(!continuation.contains("singleColumnBrowseResultsRenderer"))
        #expect(continuation.components(separatedBy: "musicCarouselShelfRenderer(").count == 2, "one shelf list, not two")
        for homeMask in [FieldMasks.homeFeed, FieldMasks.homeContinuation] {
            #expect(!homeMask.contains("gridRenderer"))
            #expect(!homeMask.contains("musicNavigationButtonRenderer"))
            for shelf in ["musicCarouselShelfRenderer(", "musicShelfRenderer("] {
                let bodies = Self.bodies(after: shelf, in: homeMask)
                #expect(!bodies.isEmpty && bodies.allSatisfy { $0.contains("musicMultiRowListItemRenderer") }, "the Podcasts mood's episodes")
            }
        }
    }

    @Test func playlistFirstPagesAndContinuationsEachSendOnlyTheirOwnShape() {
        let tracks = FieldMasks.playlistTracks(authenticated: true)
        #expect(tracks.contains("musicPlaylistShelfRenderer"))
        #expect(tracks.contains("continuationItemRenderer.continuationEndpoint"))
        for first in [tracks, FieldMasks.videoIdsOnly(authenticated: true)] {
            #expect(first.contains("twoColumnBrowseResultsRenderer"))
            #expect(first.contains("singleColumnBrowseResultsRenderer"))
            #expect(!first.contains("appendContinuationItemsAction"))
            #expect(!first.contains("continuationContents"))
        }
        for more in [FieldMasks.playlistContinuation(authenticated: true), FieldMasks.videoIdsContinuation(authenticated: true)] {
            #expect(more.contains("appendContinuationItemsAction.continuationItems"))
            #expect(more.contains("musicPlaylistShelfContinuation"))
            #expect(more.contains("musicShelfContinuation"))
            #expect(!more.contains("BrowseResultsRenderer"))
        }
    }

    @Test func rowsAndQueueItemsAskForTheirLikeOnlyWhenSignedIn() {
        let like = "menu.menuRenderer.topLevelButtons.likeButtonRenderer.likeStatus"
        #expect(FieldMasks.browse.contains(",\(like))"))
        #expect(FieldMasks.radio(authenticated: true).contains("musicVideoType,\(like))"))
        #expect(FieldMasks.radio(authenticated: true).contains("playlistPanelVideoWrapperRenderer.primaryRenderer.playlistPanelVideoRenderer"))
        #expect(!FieldMasks.radio(authenticated: false).contains("likeStatus"))
        #expect(!FieldMasks.jamTrack.contains("likeStatus"))
        // Menu fields share one menu.menuRenderer(...) group when both likeStatus and items are requested
        for grouped in [
            FieldMasks.history,
            FieldMasks.album(authenticated: true, isUpload: false),
            FieldMasks.uploads(includeDeleteMenu: true),
            FieldMasks.playlistContinuation(authenticated: true, includeDeleteMenu: true),
        ] {
            #expect(grouped.contains("menu.menuRenderer(topLevelButtons.likeButtonRenderer.likeStatus,items."))
        }
    }

    @Test func publicRowsOmitAccountActionsAndOnlyPlaylistWalksAskForEntryIDs() {
        for mask in [
            FieldMasks.search(.songs), FieldMasks.searchContinuation, FieldMasks.exploreHome, FieldMasks.charts,
            FieldMasks.artist(authenticated: false), FieldMasks.artistSongs(authenticated: false),
            FieldMasks.album(authenticated: false, isUpload: false), FieldMasks.related,
            FieldMasks.radio(authenticated: false), FieldMasks.jamTrack,
        ] {
            #expect(!mask.contains("likeButtonRenderer.likeStatus"))
            #expect(!mask.contains("playlistSetVideoId"))
        }
        for authenticated in [true, false] {
            for mask in [
                FieldMasks.playlistTracks(authenticated: authenticated),
                FieldMasks.playlistPage(authenticated: authenticated),
                FieldMasks.playlistContinuation(authenticated: authenticated),
            ] {
                #expect(mask.contains("playlistSetVideoId"))
                #expect(mask.contains("likeButtonRenderer.likeStatus") == authenticated)
            }
        }
        #expect(FieldMasks.charts.contains("navigationEndpoint.browseEndpoint(browseId,params,"))
        #expect(!FieldMasks.charts.contains("searchEndpoint.query"))
        #expect(!FieldMasks.charts.contains("gridRenderer"))
        #expect(!FieldMasks.charts.contains("musicImmersiveCarouselShelfRenderer"))
        #expect(!FieldMasks.charts.contains("musicMultiRowListItemRenderer"))
        #expect(!FieldMasks.charts.contains("musicNavigationButtonRenderer"))
        #expect(!FieldMasks.exploreHome.contains("gridRenderer"))
        #expect(!FieldMasks.exploreHome.contains("musicImmersiveCarouselShelfRenderer"))
        #expect(!FieldMasks.exploreHome.contains("searchEndpoint.query"))
        #expect(!FieldMasks.exploreHome.contains("nextContinuationData"))
        #expect(!FieldMasks.search(.albums).contains("params"))
        // Album track rows reuse the header cover and only list tracks
        for albumMask in [
            FieldMasks.album(authenticated: false, isUpload: false),
            FieldMasks.album(authenticated: true, isUpload: false),
        ] {
            let rows = Self.bodies(after: "musicResponsiveListItemRenderer(", in: albumMask)
            #expect(!rows.isEmpty)
            #expect(rows.allSatisfy { !$0.contains("thumbnail(") && !$0.contains("navigationEndpoint.browseEndpoint(") })
        }
    }

    @Test func libraryShelvesAndSlimMasksStayWithinHeaderBudgets() {
        #expect(FieldMasks.search(.songs).utf8.count < 1_000)
        #expect(FieldMasks.exploreHome.utf8.count < 3_000)
        #expect(FieldMasks.charts.utf8.count < 3_800)
        #expect(FieldMasks.gridContinuation.utf8.count < 1_600)
        #expect(FieldMasks.libraryCardsContinuation.utf8.count < 2_600)
        #expect(FieldMasks.libraryShelf(.playlists).utf8.count < 1_800)
        #expect(FieldMasks.libraryShelf(.songs).utf8.count < 2_100)
        #expect(FieldMasks.libraryShelf(.artists).utf8.count < 2_700)
        #expect(!FieldMasks.libraryShelf(.albums).contains("musicShelfRenderer"))
        #expect(!FieldMasks.libraryShelf(.songs).contains("gridRenderer"))
        #expect(FieldMasks.playlistContinuation(authenticated: false).utf8.count < 4_096)
        #expect(FieldMasks.album(authenticated: false, isUpload: false).utf8.count < 5_000)
        #expect(FieldMasks.playlistPage(authenticated: false).utf8.count < 10_000)
    }
}
