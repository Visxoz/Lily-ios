import Foundation
import Testing
@testable import YTMCore

// From ytmusicapi and youtui as uploads are private, names invented
@Suite struct UploadsTests {
    private let uploadWatch = watchConfig("MUSIC_VIDEO_TYPE_PRIVATELY_OWNED_TRACK")

    /// A songs list row, its artist link of unknown page type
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
    {"musicResponsiveListItemRenderer":{"flexColumns":[\#(column(#"{"text":"Shuffle all"}"#))],
      "navigationEndpoint":{"watchPlaylistEndpoint":{"playlistId":"MLPT"}}}}
    """#

    private let artistId = "FEmusic_library_privately_owned_artist_detaila_po_x"

    /// Uploaded artists' list row, a count of songs where an artist's has subscribers
    private var artistRow: String {
        #"""
        {"musicResponsiveListItemRenderer":{
          "thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[{"url":"https://i9.ytimg.com/vi_locker/up1/locker.png?sqp=a&rs=b","width":120,"height":120}]}}},
          "flexColumns":[\#(column(#"{"text":"The Lanterns"}"#)),\#(column(#"{"text":"11 songs"}"#))],
          "navigationEndpoint":\#(browse(artistId, "MUSIC_PAGE_TYPE_ARTIST"))}}
        """#
    }

    /// A song row whose menu's Delete song confirms by its entity, as ytmusicapi's `parse_uploaded_items` reads it
    private func deletableRow(_ entity: String) -> String {
        #"""
        {"musicResponsiveListItemRenderer":{
          "overlay":{"musicItemThumbnailOverlayRenderer":{"content":{"musicPlayButtonRenderer":{"playNavigationEndpoint":{"watchEndpoint":{"videoId":"up3",\#(uploadWatch)}}}}}},
          "flexColumns":[
            \#(column(#"{"text":"Night Ferry","navigationEndpoint":{"watchEndpoint":{"videoId":"up3"}}}"#)),
            \#(column(#"{"text":"The Lanterns","navigationEndpoint":\#(browse(artistId, "MUSIC_PAGE_TYPE_UNKNOWN"))}"#))],
          "menu":{"menuRenderer":{"items":[
            {"menuServiceItemRenderer":{"serviceEndpoint":{"queueAddEndpoint":{"queueTarget":{"videoId":"up3"}}}}},
            {"menuNavigationItemRenderer":{"icon":{"iconType":"DELETE"},"navigationEndpoint":{"confirmDialogEndpoint":{"content":{"confirmDialogRenderer":{
              "confirmButton":{"buttonRenderer":{"command":{"musicDeletePrivatelyOwnedEntityCommand":{"entityId":"\#(entity)"}}}}}}}}}}]}},
          "playlistItemData":{"videoId":"up3"}}}
        """#
    }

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

    @Test func aDeletedUploadRecountsTheHeaderAtOnceAndItsUndoToo() throws {
        let songs = (1...3).map { n in
            var track = Track(id: "up\(n)", title: "Song \(n)", duration: 600, isUpload: true)
            track.uploadEntity = "t_po_\(n)"
            return track
        }
        let ref = AlbumRef(id: "FEmusic_library_privately_owned_release_detailb_po_y", name: "Harbour Lights")
        let album = AlbumDetails(
            ref: ref, type: .album, artists: [], year: 2015, description: nil, cover: .missing, playlistId: nil,
            saved: nil, trackCount: 3, tracks: songs, versions: nil
        ).page
        var edited = album
        let removed = edited.takeUpload("t_po_2")
        let taken = try #require(removed)
        #expect(edited.header?.meta == "2015 • " + Formatting.songs(2, seconds: 1200), "the year kept")
        #expect(edited.putUpload(taken.track, at: taken.at) == 1)
        #expect(edited.header == album.header, "put back as it was")

        var whole = Page(header: PageHeader(title: "Uploads"), sections: [.tracks(TrackSection(title: "", tracks: songs, mode: .section))])
        whole.header?.count = 3
        whole.header?.meta = Formatting.playlistMeta(count: 3, tracks: songs)
        _ = whole.takeUpload("t_po_1")
        #expect(whole.header?.count == 2 && whole.header?.meta == Formatting.playlistMeta(count: 2, tracks: Array(songs[1...])), "a list loaded whole")

        var unworded = Page(header: PageHeader(title: "Uploads"), sections: [.tracks(TrackSection(title: "", tracks: songs, mode: .section))])
        _ = unworded.takeUpload("t_po_1")
        #expect(unworded.header?.meta == "" && unworded.header?.count == nil, "nothing said, nothing added")
    }

    @Test func readsUploadedArtistsAsCardsCountingTheirSongs() throws {
        let shelf = Renderers.uploadsShelf(in: try json(uploadsTab(#"""
        {"contents":[{"musicShelfRenderer":{"contents":[\#(artistRow)],"continuations":[{"nextContinuationData":{"continuation":"MORE"}}]}}]}
        """#)))
        #expect(Renderers.continuation(shelf) == "MORE")
        let card = try #require(Renderers.cards(LibraryList.items(shelf)).first)
        #expect(card.kind == .artist && card.id == artistId && card.route == .artist(artistId) && card.title == "The Lanterns")
        #expect(card.subtitle == Formatting.songs(11), "songs, not subscribers")
        #expect(card.isUpload && !card.seedsRadio && card.artist == nil, "no radio and no one to block")
        #expect(card.link == "https://music.youtube.com/browse/\(artistId)", "no channel")
        #expect(Route.artist(artistId).isUpload && !Route.artist("UCx").isUpload)
        #expect(Route.artist("UCx").link == "https://music.youtube.com/channel/UCx")
    }

    @Test func artistCardsCountSongsWhereTheySayAndElseSubscribers() throws {
        func card(_ id: String, _ count: String, _ pageType: String) throws -> Card? {
            Renderers.listCard(try json(#"{"flexColumns":[\#(column(#"{"text":"Someone"}"#)),\#(column(#"{"text":"\#(count)"}"#))],"navigationEndpoint":\#(browse(id, pageType))}"#))
        }
        #expect(try card("UCs", "16 songs", "MUSIC_PAGE_TYPE_ARTIST")?.subtitle == Formatting.songs(16), "Library's artists count songs")
        #expect(try card("UCt", "152K subscribers", "MUSIC_PAGE_TYPE_ARTIST")?.subtitle == "152K subscribers")
        let unseen = try card(artistId, "11 songs", "MUSIC_PAGE_TYPE_UNKNOWN")
        #expect(unseen?.kind == .artist && unseen?.route == .artist(artistId), "an uploaded artist whatever its page type")
    }

    @Test func anUploadedArtistsPageListsItsSongsEachWithWhatDeletesIt() throws {
        let response = try json(#"""
        {"header":{"musicHeaderRenderer":{"title":{"runs":[{"text":"The Lanterns"}]}}},
         "contents":{"singleColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"selected":true,"content":{"sectionListRenderer":{"contents":[
           {"musicShelfRenderer":{"contents":[\#(shuffleRow),\#(deletableRow("t_po_CICr2crg7OWpchDpjPjrBA"))],"continuations":[{"nextContinuationData":{"continuation":"NEXT"}}]}}]}}}}]}}}
        """#)
        let page = YTMusic.uploadedArtist(response)
        #expect(page.header?.title == "The Lanterns")
        #expect(page.headerTracks.count == 1, "the Shuffle all row isn't a song")
        let track = try #require(page.headerTracks.first)
        #expect(track.isUpload && track.uploadEntity == "t_po_CICr2crg7OWpchDpjPjrBA")
        guard case .tracks(let next, _, _)? = page.more else { throw Unexpected() }
        #expect(next == "NEXT")
        #expect(page.kept.headerTracks.allSatisfy { $0.uploadEntity == nil }, "never saved")
        let plain = try json(songRow)
        #expect(Renderers.tracks([plain]).first?.uploadEntity == nil, "a row without Delete song")
        let albums = try json(deletableRow("b_po_CICr2crg7OWpchIQSGFyYm91ciBMaWdodHM"))
        #expect(Renderers.tracks([albums]).first?.uploadEntity == nil, "an album's entity would delete the whole album")

        var edited = page
        let removed = edited.takeUpload("t_po_CICr2crg7OWpchDpjPjrBA")
        let taken = try #require(removed)
        #expect(taken.at == 0 && edited.headerTracks.isEmpty)
        let back = edited.putUpload(taken.track, at: taken.at)
        let twice = edited.putUpload(taken.track, at: taken.at)
        #expect(back == 0 && twice == nil, "never twice")
    }

    @Test func deletesBySongOrAlbumEntity() throws {
        #expect(try YTMusic.deleteUploadBody("t_po_CICr2crg7OWpchDpjPjrBA") == ["entityId": "t_po_CICr2crg7OWpchDpjPjrBA"])
        let album = Route.album("FEmusic_library_privately_owned_release_detailb_po_CICr2crg7OWpchIQSGFyYm91ciBMaWdodHMaDFRoZSBMYW50ZXJucyIDZ3BtIGRlbHV4ZQ")
        let entity = try #require(album.uploadEntity)
        #expect(entity.hasPrefix("b_po_") && entity.utf8.count > 64, "longer than other edits' IDs")
        #expect(try YTMusic.deleteUploadBody(entity) == ["entityId": entity])
        #expect(Route.album("MPREb_x").uploadEntity == nil && Route.artist(artistId).uploadEntity == nil)
        #expect(throws: YTMError.self) { try YTMusic.deleteUploadBody("") }
        #expect(throws: YTMError.self) { try YTMusic.deleteUploadBody("t_po_\"}") }
        #expect(throws: YTMError.self) { try YTMusic.deleteUploadBody(String(repeating: "A", count: 1_025)) }
    }

    @Test func theMarkIsSavedOnlyForUploads() throws {
        let song = try JSONEncoder().encode(Track(id: "s", title: "Song"))
        #expect(!String(decoding: song, as: UTF8.self).contains("upload"))
        let upload = try JSONEncoder().encode(Track(id: "u", title: "Upload", isUpload: true))
        #expect(try JSONDecoder().decode(Track.self, from: upload).isUpload)
    }
}

private struct Unexpected: Error {}
