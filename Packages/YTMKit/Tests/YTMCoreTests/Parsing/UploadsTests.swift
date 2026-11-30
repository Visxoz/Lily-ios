import Foundation
import Testing
@testable import YTMCore

// Cut from what ytmusicapi and youtui parse, as uploads are private, names invented
@Suite struct UploadsTests {
    private let uploadWatch = watchConfig("MUSIC_VIDEO_TYPE_PRIVATELY_OWNED_TRACK")

    /// As the songs list has them, the artist's upload link of unknown page type
    private var songRow: String {
        #"""
        {"musicResponsiveListItemRenderer":{
          "thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[{"url":"https://i9.ytimg.com/vi_locker/up1/locker.png?sqp=a&rs=b","width":120,"height":120}]}}},
          "overlay":{"musicItemThumbnailOverlayRenderer":{"content":{"musicPlayButtonRenderer":{"playNavigationEndpoint":{"watchEndpoint":{"videoId":"up1",\#(uploadWatch)}}}}}},
          "flexColumns":[
            \#(column(#"{"text":"Paper Boats","navigationEndpoint":{"watchEndpoint":{"videoId":"up1"}}}"#)),
            \#(column(#"{"text":"The Lanterns","navigationEndpoint":\#(browse("FEmusic_library_privately_owned_artist_detaila_po_x", "MUSIC_PAGE_TYPE_UNKNOWN"))}"#)),
            \#(column(#"{"text":"Harbour Lights","navigationEndpoint":\#(browse("FEmusic_library_privately_owned_release_detailb_po_y", "MUSIC_PAGE_TYPE_ALBUM"))}"#))],
          "fixedColumns":[{"musicResponsiveListItemFixedColumnRenderer":{"text":{"runs":[{"text":"5:46"}]}}}],
          "playlistItemData":{"videoId":"up1"}}}
        """#
    }

    private let shuffleRow = #"""
    {"musicResponsiveListItemRenderer":{"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Shuffle all"}]}}}],
      "navigationEndpoint":{"watchPlaylistEndpoint":{"playlistId":"MLPT"}}}}
    """#

    /// Library's tab first and unselected, uploads second
    private func uploadsTab(_ list: String) -> String {
        #"""
        {"contents":{"singleColumnBrowseResultsRenderer":{"tabs":[
          {"tabRenderer":{"title":"Library","selected":false,"content":{"sectionListRenderer":{"continuations":[{"reloadContinuationData":{"continuation":"LIBRARY"}}]}}}},
          {"tabRenderer":{"title":"Uploads","selected":true,"content":{"sectionListRenderer":\#(list)}}}]}}}
        """#
    }

    @Test func readsUploadedSongsFromTheSelectedTabWithTheShelfsToken() throws {
        let response = try json(uploadsTab(#"""
        {"contents":[{"musicShelfRenderer":{"contents":[\#(shuffleRow),\#(songRow)],"continuations":[{"nextContinuationData":{"continuation":"NEXT"}}]}}]}
        """#))
        let shelf = Renderers.uploadsShelf(in: response)
        let token = Renderers.continuation(shelf)
        #expect(token == "NEXT")
        let page = YTMusic.songsPage(PageHeader(title: "Uploads"), LibraryList.items(shelf), next: token)
        #expect(page.headerTracks.count == 1, "the Shuffle all row isn't a song")
        let track = try #require(page.headerTracks.first)
        #expect(track.id == "up1" && track.title == "Paper Boats" && track.duration == 346)
        #expect(track.isUpload && !track.isVideo, "an upload has no song version to swap in")
        #expect(track.artists == [ArtistRef(id: nil, name: "The Lanterns")], "an upload artist's page isn't an artist page")
        #expect(track.album?.id == "FEmusic_library_privately_owned_release_detailb_po_y")
        #expect(track.thumbnail?.hasPrefix("https://i9.ytimg.com/vi_locker/up1/") == true)
        guard case .tracks(let next, _, let fetched)? = page.more else { throw Unexpected() }
        #expect(next == "NEXT" && fetched == 1)
    }

    @Test func laterBatchesAreUploadsToo() throws {
        let batch = try json(#"{"continuationContents":{"musicShelfContinuation":{"contents":[\#(songRow)],"continuations":[{"nextContinuationData":{"continuation":"AGAIN"}}]}}}"#)
        let (items, token) = Renderers.continuationItems(in: batch)
        let tracks = Renderers.tracks(items)
        #expect(token == "AGAIN" && tracks.count == 1 && tracks.allSatisfy(\.isUpload))
    }

    @Test func readsUploadedAlbumsWithTheGridsToken() throws {
        let tile = #"""
        {"musicTwoRowItemRenderer":{"title":{"runs":[{"text":"Harbour Lights"}]},
          "subtitle":{"runs":[{"text":"Album"},{"text":" • "},{"text":"The Lanterns","navigationEndpoint":\#(browse("FEmusic_library_privately_owned_artist_detaila_po_x", "MUSIC_PAGE_TYPE_UNKNOWN"))}]},
          "navigationEndpoint":\#(browse("FEmusic_library_privately_owned_release_detailb_po_y", "MUSIC_PAGE_TYPE_ALBUM"))}}
        """#
        let grid = #"{"gridRenderer":{"items":[\#(tile)],"continuations":[{"nextContinuationData":{"continuation":"MORE"}}]}}"#
        let wrapped = try json(uploadsTab(#"{"contents":[{"itemSectionRenderer":{"contents":[\#(grid)]}}]}"#))
        #expect(Renderers.continuation(Renderers.uploadsShelf(in: wrapped)) == "MORE", "an item section may wrap the grid")
        let shelf = Renderers.uploadsShelf(in: try json(uploadsTab(#"{"contents":[\#(grid)]}"#)))
        #expect(Renderers.continuation(shelf) == "MORE")
        let card = try #require(Renderers.cards(LibraryList.items(shelf)).first)
        #expect(card.kind == .album && card.route == .album("FEmusic_library_privately_owned_release_detailb_po_y"))
        #expect(card.isUpload && card.subtitle.hasSuffix("The Lanterns"))
        #expect(!Card(kind: .album, id: "MPREb_x", title: "Elsewhere").isUpload)
    }

    @Test func anUploadedAlbumOpensAsAnAlbumWithoutARadio() throws {
        let row = #"""
        {"musicResponsiveListItemRenderer":{
          "overlay":{"musicItemThumbnailOverlayRenderer":{"content":{"musicPlayButtonRenderer":{"playNavigationEndpoint":{"watchEndpoint":{"videoId":"up2",\#(uploadWatch)}}}}}},
          "flexColumns":[
            \#(column(#"{"text":"Low Tide","navigationEndpoint":{"watchEndpoint":{"videoId":"up2"}}}"#)),
            {"musicResponsiveListItemFlexColumnRenderer":{}},
            \#(column(#"{"text":"Harbour Lights","navigationEndpoint":\#(browse("FEmusic_library_privately_owned_release_detailb_po_y", "MUSIC_PAGE_TYPE_ALBUM"))}"#))],
          "fixedColumns":[{"musicResponsiveListItemFixedColumnRenderer":{"text":{"runs":[{"text":"3:37"}]}}}],
          "playlistItemData":{"videoId":"up2"},"index":{"runs":[{"text":"1"}]}}}
        """#
        let response = try json(#"""
        {"header":{"musicDetailHeaderRenderer":{"title":{"runs":[{"text":"Harbour Lights"}]},
          "subtitle":{"runs":[{"text":"Album"},{"text":" • "},{"text":"The Lanterns","navigationEndpoint":\#(browse("FEmusic_library_privately_owned_artist_detaila_po_x", "MUSIC_PAGE_TYPE_UNKNOWN"))},{"text":" • "},{"text":"2015"}]},
          "secondSubtitle":{"runs":[{"text":"9 songs"},{"text":" • "},{"text":"40 minutes"}]},
          "menu":{"menuRenderer":{"topLevelButtons":[{"buttonRenderer":{"navigationEndpoint":{"watchPlaylistEndpoint":{"playlistId":"MLPRb_po_y"}}}}]}}}},
         "contents":{"singleColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[{"musicShelfRenderer":{"contents":[\#(row)]}}]}}}}]}}}
        """#)
        let album = try Renderers.album(response, id: "FEmusic_library_privately_owned_release_detailb_po_y")
        #expect(album.trackCount == 9 && !album.needsPlaylist, "an upload's playlist is the account's alone, so none is asked for")
        let page = album.page
        #expect(page.header?.radioId == nil && page.header?.playlistId == "MLPRb_po_y")
        #expect(page.header?.subtitle == "The Lanterns" && page.header?.meta.hasPrefix("2015") == true)
        let track = try #require(page.headerTracks.first)
        #expect(track.isUpload && track.trackNumber == 1 && track.artists.map(\.name) == ["The Lanterns"])
    }

    @Test func theMarkIsSavedOnlyForUploadsAndOlderFilesDecode() throws {
        let older = try JSONDecoder().decode(Track.self, from: Data(#"{"id":"a","title":"Old","artists":[],"isVideo":false}"#.utf8))
        #expect(!older.isUpload)
        let song = try JSONEncoder().encode(Track(id: "s", title: "Song"))
        #expect(!String(decoding: song, as: UTF8.self).contains("upload"))
        let upload = try JSONEncoder().encode(Track(id: "u", title: "Upload", isUpload: true))
        #expect(try JSONDecoder().decode(Track.self, from: upload).isUpload)
    }
}

private struct Unexpected: Error {}
