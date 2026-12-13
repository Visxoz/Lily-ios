import Foundation
import Testing
@testable import YTMCore

@Suite struct FieldMasksTests {
    private static let allMasks: [(name: String, mask: String)] = [
        ("browse(auth)", FieldMasks.browse(authenticated: true)),
        ("browse(anon)", FieldMasks.browse(authenticated: false)),
        ("homeContinuation", FieldMasks.homeContinuation),
        ("homeFeed", FieldMasks.homeFeed),
        ("moodsAndGenres", FieldMasks.moodsAndGenres),
        ("genrePage", FieldMasks.genrePage),
        ("browsePage(auth)", FieldMasks.browsePage(authenticated: true)),
        ("browsePage(anon)", FieldMasks.browsePage(authenticated: false)),
        ("nextBatch(auth)", FieldMasks.nextBatch(authenticated: true)),
        ("nextBatch(anon)", FieldMasks.nextBatch(authenticated: false)),
        ("playlistTracks(auth)", FieldMasks.playlistTracks(authenticated: true)),
        ("playlistTracks(anon)", FieldMasks.playlistTracks(authenticated: false)),
        ("playlistTracks(auth,delete)", FieldMasks.playlistTracks(authenticated: true, includeDeleteMenu: true)),
        ("playlistTracks(anon,delete)", FieldMasks.playlistTracks(authenticated: false, includeDeleteMenu: true)),
        ("videoIdsOnly(auth)", FieldMasks.videoIdsOnly(authenticated: true)),
        ("videoIdsOnly(anon)", FieldMasks.videoIdsOnly(authenticated: false)),
        ("playlistPage(auth)", FieldMasks.playlistPage(authenticated: true)),
        ("playlistPage(anon)", FieldMasks.playlistPage(authenticated: false)),
        ("album(auth,normal)", FieldMasks.album(authenticated: true, isUpload: false)),
        ("album(anon,normal)", FieldMasks.album(authenticated: false, isUpload: false)),
        ("album(auth,upload)", FieldMasks.album(authenticated: true, isUpload: true)),
        ("album(anon,upload)", FieldMasks.album(authenticated: false, isUpload: true)),
        ("radarAlbum", FieldMasks.radarAlbum),
        ("artist(auth)", FieldMasks.artist(authenticated: true)),
        ("artist(anon)", FieldMasks.artist(authenticated: false)),
        ("artistReleases", FieldMasks.artistReleases),
        ("artistDiscography", FieldMasks.artistDiscography),
        ("podcastHeader(auth)", FieldMasks.podcastHeader(authenticated: true)),
        ("podcastHeader(anon)", FieldMasks.podcastHeader(authenticated: false)),
        ("searchTopResult", FieldMasks.searchTopResult),
        ("searchFiltered(auth)", FieldMasks.searchFiltered(authenticated: true)),
        ("searchFiltered(anon)", FieldMasks.searchFiltered(authenticated: false)),
        ("searchContinuation", FieldMasks.searchContinuation),
        ("searchSuggestions", FieldMasks.searchSuggestions),
        ("libraryShelf", FieldMasks.libraryShelf),
        ("libraryArtists", FieldMasks.libraryArtists),
        ("likedMusicCard", FieldMasks.likedMusicCard),
        ("history", FieldMasks.history),
        ("uploads(delete)", FieldMasks.uploads(includeDeleteMenu: true)),
        ("uploads(plain)", FieldMasks.uploads(includeDeleteMenu: false)),
        ("uploadedArtist", FieldMasks.uploadedArtist),
        ("rating", FieldMasks.rating),
        ("radio(auth)", FieldMasks.radio(authenticated: true)),
        ("radio(anon)", FieldMasks.radio(authenticated: false)),
        ("lyricsNext", FieldMasks.lyricsNext),
        ("aiTag", FieldMasks.aiTag),
        ("lyricsNextWithLength", FieldMasks.lyricsNextWithLength),
        ("timedLyrics", FieldMasks.timedLyrics),
        ("plainLyrics", FieldMasks.plainLyrics),
        ("related", FieldMasks.related),
        ("credits", FieldMasks.credits),
        ("getAddToPlaylist", FieldMasks.getAddToPlaylist),
        ("signedInOnly", FieldMasks.signedInOnly),
        ("createPlaylistResponse", FieldMasks.createPlaylistResponse),
        ("editResponse", FieldMasks.editResponse),
        ("editPlaylistResponse", FieldMasks.editPlaylistResponse),
        ("feedbackResponse", FieldMasks.feedbackResponse),
        ("songLibrary", FieldMasks.songLibrary),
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
            FieldMasks.browse(authenticated: false),
            FieldMasks.moodsAndGenres,
            FieldMasks.genrePage,
            FieldMasks.browsePage(authenticated: false),
            FieldMasks.nextBatch(authenticated: false),
            FieldMasks.playlistTracks(authenticated: false),
            FieldMasks.playlistPage(authenticated: false),
            FieldMasks.album(authenticated: false, isUpload: false),
            FieldMasks.radarAlbum,
            FieldMasks.artist(authenticated: false),
            FieldMasks.artistReleases,
            FieldMasks.artistDiscography,
            FieldMasks.podcastHeader(authenticated: false),
            FieldMasks.radio(authenticated: false),
            FieldMasks.searchTopResult,
            FieldMasks.searchFiltered(authenticated: false),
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
        #expect(FieldMasks.browse(authenticated: true).contains("responseContext(visitorData,serviceTrackingParams)"))
        #expect(FieldMasks.radio(authenticated: true).contains("responseContext(visitorData,serviceTrackingParams)"))
        #expect(FieldMasks.searchFiltered(authenticated: true).hasPrefix("responseContext(visitorData,serviceTrackingParams),"))
        #expect(FieldMasks.searchFiltered(authenticated: false).contains("tabs.tabRenderer(selected,content."))
    }

    @Test func searchMasksOmitBrowseOnlyActionsAndRatingHarvestsLyricsTab() {
        for mask in [
            FieldMasks.searchTopResult, FieldMasks.searchFiltered(authenticated: false), FieldMasks.searchFiltered(authenticated: true),
            FieldMasks.searchContinuation, FieldMasks.searchSuggestions,
        ] {
            #expect(!mask.contains("onResponseReceivedActions"))
        }
        #expect(FieldMasks.rating.contains("likeButtonRenderer.likeStatus"))
        #expect(FieldMasks.rating.contains("watchNextTabbedResultsRenderer.tabs.tabRenderer(unselectable,endpoint.browseEndpoint"))
        #expect(FieldMasks.radio(authenticated: false).contains("tabs.tabRenderer(unselectable,endpoint.browseEndpoint"))
        #expect(FieldMasks.lyricsNextWithLength.contains("tabs.tabRenderer(unselectable,endpoint.browseEndpoint"))
        #expect(!FieldMasks.album(authenticated: true, isUpload: false).contains("musicDeletePrivatelyOwnedEntityCommand"))
        #expect(FieldMasks.album(authenticated: true, isUpload: true).contains("musicDeletePrivatelyOwnedEntityCommand"))
        #expect(!FieldMasks.uploads(includeDeleteMenu: false).contains("musicDeletePrivatelyOwnedEntityCommand"))
        #expect(FieldMasks.uploads(includeDeleteMenu: true).contains("musicDeletePrivatelyOwnedEntityCommand"))
        #expect(!FieldMasks.playlistTracks(authenticated: true).contains("musicDeletePrivatelyOwnedEntityCommand"))
        #expect(FieldMasks.playlistTracks(authenticated: true, includeDeleteMenu: true).contains("musicDeletePrivatelyOwnedEntityCommand"))
        #expect(FieldMasks.radarAlbum.contains("singleColumnBrowseResultsRenderer"))
        #expect(FieldMasks.browsePage(authenticated: false).contains("musicResponsiveHeaderRenderer.title(simpleText,runs.text)"))
        for mask in [FieldMasks.nextBatch(authenticated: true), FieldMasks.libraryShelf, FieldMasks.libraryArtists] {
            let grids = Self.bodies(after: "gridContinuation(", in: mask)
            #expect(!grids.isEmpty && grids.allSatisfy { $0.contains("continuationItemRenderer.continuationEndpoint(") })
        }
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
        for mask in [FieldMasks.browse(authenticated: true), FieldMasks.homeFeed, FieldMasks.homeContinuation] {
            let homeRows = Self.bodies(after: "musicResponsiveListItemRenderer(", in: mask)
            #expect(!homeRows.isEmpty && homeRows.allSatisfy { $0.contains("watchEndpoint(videoId,playlistId,") })
        }
        // Non-Home rows omit watchEndpoint.playlistId completely
        for mask in [
            FieldMasks.browse(authenticated: false),
            FieldMasks.playlistTracks(authenticated: true),
            FieldMasks.searchFiltered(authenticated: false),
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
        for authenticated in [true, false] {
            let browse = FieldMasks.browse(authenticated: authenticated)
            #expect(browse.contains(firstPage), "a first page keeps its shelves and the token to the next")
            #expect(!browse.contains("continuationContents"))
            #expect(browse.components(separatedBy: "musicCarouselShelfRenderer(").count == 2, "one shelf list, not two")
        }
        // Plain Home's first page is the signed-in one with the mood chips over it
        let home = FieldMasks.homeFeed
        #expect(home.hasPrefix(FieldMasks.browse(authenticated: true).dropLast()), "the same shelves and token")
        #expect(home.hasSuffix(
            ",header.chipCloudRenderer.chips.chipCloudChipRenderer(text(simpleText,runs.text),navigationEndpoint.browseEndpoint(browseId,params)))"
        ))
        #expect(!FieldMasks.browse(authenticated: true).contains("chipCloudRenderer"), "a mood's feed leaves its chips unread")
        let continuation = FieldMasks.homeContinuation
        #expect(continuation.hasPrefix("responseContext(visitorData,serviceTrackingParams),"))
        #expect(continuation.contains("continuationContents.sectionListContinuation(continuations.nextContinuationData.continuation,"))
        #expect(!continuation.contains("singleColumnBrowseResultsRenderer"))
        #expect(continuation.components(separatedBy: "musicCarouselShelfRenderer(").count == 2, "one shelf list, not two")
    }

    @Test func rowsAndQueueItemsAskForTheirLike() {
        let like = "menu.menuRenderer.topLevelButtons.likeButtonRenderer.likeStatus"
        #expect(FieldMasks.browse(authenticated: true).contains(",\(like))"))
        #expect(FieldMasks.radio(authenticated: true).contains("musicVideoType,\(like))"))
    }
}
