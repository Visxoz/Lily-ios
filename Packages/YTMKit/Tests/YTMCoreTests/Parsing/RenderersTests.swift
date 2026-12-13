import Foundation
import Testing
@testable import YTMCore

/// A carousel of tiles, one malformed, and a carousel of list items.
private let homePage = #"""
{"contents":{"singleColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{
  "contents":[
    {"musicCarouselShelfRenderer":{"header":{"musicCarouselShelfBasicHeaderRenderer":{"title":{"runs":[{"text":"Listen again"}]}}},
      "contents":[
        {"musicTwoRowItemRenderer":{"title":{"runs":[{"text":"Matt Hardy 999"}]},
          "subtitle":{"runs":[{"text":"Song"},{"text":" • "},{"text":"Trippie Redd","navigationEndpoint":{"browseEndpoint":{"browseId":"UCa"}}},{"text":" & "},{"text":"Juice WRLD","navigationEndpoint":{"browseEndpoint":{"browseId":"UCb"}}}]},
          "thumbnailRenderer":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[{"url":"https://lh3.googleusercontent.com/x=w226-h226","width":226}]}}},
          "navigationEndpoint":{"watchEndpoint":{"videoId":"44zDzdf08s4",
            "watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_OMV"}}}}}},
        {"musicTwoRowItemRenderer":{"title":{"runs":[{"text":"Broken"}]},"navigationEndpoint":{"watchEndpoint":{}}}},
        {"musicTwoRowItemRenderer":{"title":{"runs":[{"text":"My Supermix"}]},"subtitle":{"runs":[{"text":"Juice WRLD, MXZI"}]},
          "navigationEndpoint":{"browseEndpoint":{"browseId":"VLRDTMAK5uy_kset","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_PLAYLIST"}}}}}}
      ]}},
    {"musicCarouselShelfRenderer":{"header":{"musicCarouselShelfBasicHeaderRenderer":{"title":{"runs":[{"text":"Quick picks"}]}}},
      "contents":[
        {"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"TjsfgUkT0eg"},
          "overlay":{"musicItemThumbnailOverlayRenderer":{"content":{"musicPlayButtonRenderer":{"playNavigationEndpoint":{"watchEndpoint":{"videoId":"TjsfgUkT0eg",
            "watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_ATV"}}}}}}}},
          "flexColumns":[
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Plug Walk"}]}}},
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Rich The Kid","navigationEndpoint":{"browseEndpoint":{"browseId":"UCr"}}},{"text":" • "},{"text":"565M plays"}]}}},
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"The World Is Yours","navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_1",
              "browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ALBUM"}}}}}]}}}]}}
      ]}}
  ],
  "continuations":[{"nextContinuationData":{"continuation":"TOKEN"}}]}}}}]}}}
"""#

@Suite struct ShelfTests {
    @Test func parsesCardAndTrackShelves() throws {
        let list = Renderers.sectionList(in: try json(homePage))
        #expect(Renderers.continuation(list) == "TOKEN")
        let sections = Renderers.sections(list, context: ItemContext(subtitles: .asShown))
        guard case .cards(let listen)? = sections.first, case .tracks(let picks)? = sections.last else {
            Issue.record("expected a card shelf then a track shelf")
            return
        }
        #expect(listen.title == "Listen again" && listen.layout == .carousel)
        #expect(listen.cards.count == 2, "the item in an unexpected shape is skipped")
        #expect(listen.cards[0].kind == .song)
        #expect(listen.cards[0].subtitle == "Song • Trippie Redd & Juice WRLD")
        let song = try #require(listen.cards[0].track)
        #expect(song.id == "44zDzdf08s4" && song.isVideo)
        #expect(song.artistNames == "Trippie Redd, Juice WRLD")
        #expect(song.thumbnail == "https://lh3.googleusercontent.com/x=w120-h120-l80-rj")
        #expect(listen.cards[1].kind == .playlist && listen.cards[1].id == "RDTMAK5uy_kset", "the VL prefix is dropped")
        #expect(listen.cards[1].subtitle == "Juice WRLD, MXZI")

        #expect(picks.title == "Quick picks" && picks.mode == .section && !picks.numbered)
        let track = picks.tracks[0]
        #expect(track.title == "Plug Walk" && track.artistNames == "Rich The Kid")
        #expect(track.album == AlbumRef(id: "MPREb_1", name: "The World Is Yours"))
        #expect(!track.isVideo && track.duration == nil)
    }

    @Test func readsContinuationPagesAndTokens() throws {
        let page = try json(#"""
        {"continuationContents":{"sectionListContinuation":{
          "contents":[{"musicCarouselShelfRenderer":{"header":{"musicCarouselShelfBasicHeaderRenderer":{"title":{"runs":[{"text":"Mixed for you"}]}}},
            "contents":[{"musicTwoRowItemRenderer":{"title":{"runs":[{"text":"My Mix 1"}]},
              "navigationEndpoint":{"browseEndpoint":{"browseId":"VLRDTMAK5uy_a","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_PLAYLIST"}}}}}}]}}],
          "continuations":[{"nextContinuationData":{"continuation":""}}]}}}
        """#)
        let list = Renderers.sectionList(in: page)
        #expect(Renderers.sections(list).count == 1)
        #expect(Renderers.continuation(list) == nil, "an empty token ends the feed")

        let appended = try json(#"""
        {"onResponseReceivedActions":[{"appendContinuationItemsAction":{"continuationItems":[
          {"musicResponsiveListItemRenderer":{}},
          {"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"NEXT"}}}}]}}]}
        """#)
        let (items, token) = Renderers.continuationItems(in: appended)
        #expect(items.count == 2 && token == "NEXT")
        #expect(Renderers.token(try json(#"{"commandExecutorCommand":{"commands":[{"a":1},{"continuationCommand":{"token":"T"}}]}}"#)) == "T")
    }

    @Test func gridsOfGenresAreChipsWithTheirColours() throws {
        let grid = try json(#"""
        {"gridRenderer":{"header":{"gridHeaderRenderer":{"title":{"runs":[{"text":"Genres"}]}}},"items":[
          {"musicNavigationButtonRenderer":{"buttonText":{"runs":[{"text":"Chill"}]},"solid":{"leftStripeColor":4288988671},
            "clickCommand":{"browseEndpoint":{"browseId":"FEmusic_moods_and_genres_category","params":"ggMPOg1uX1JOQW"}}}},
          {"musicNavigationButtonRenderer":{"buttonText":{"runs":[{"text":"Charts"}]},"clickCommand":{"browseEndpoint":{"browseId":"FEmusic_charts"}}}}]}}
        """#)
        guard case .cards(let section)? = Renderers.section(grid) else {
            Issue.record("expected cards")
            return
        }
        #expect(section.layout == .chips && section.title == "Genres")
        #expect(section.cards.map(\.title) == ["Chill"], "navigation buttons are not genres")
        #expect(section.cards[0].color == 0xa4c5ff && section.cards[0].route == .genre("ggMPOg1uX1JOQW"))
    }
}

@Suite struct ItemTests {
    @Test func readsSearchResultSongs() throws {
        let item = try json(#"""
        {"flexColumnDisplayStyle":"MUSIC_RESPONSIVE_LIST_ITEM_FLEX_COLUMN_DISPLAY_STYLE_TWO_LINE_STACK",
         "thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[{"url":"https://i.ytimg.com/vi/x/a.jpg","width":120,"height":120}]}}},
         "flexColumns":[
          {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Girls","navigationEndpoint":{"watchEndpoint":{"videoId":"vid",
            "watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_ATV"}}}}}]}}},
          {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Song"},{"text":" • "},
            {"text":"aespa","navigationEndpoint":{"browseEndpoint":{"browseId":"UCaespa","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ARTIST"}}}}},
            {"text":" • "},{"text":"Girls - The 2nd Mini Album","navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_g","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ALBUM"}}}}},
            {"text":" • "},{"text":"4:01"}]}}}]}
        """#)
        let track = try #require(Renderers.track(item))
        #expect(track.id == "vid" && track.title == "Girls")
        #expect(track.artists == [ArtistRef(id: "UCaespa", name: "aespa")])
        #expect(track.album?.id == "MPREb_g" && track.duration == 241)
        #expect(!track.isVideo)
    }

    @Test func fillsAlbumTracksFromTheirPage() throws {
        let item = try json(#"""
        {"index":{"runs":[{"text":"3"}]},"playlistItemData":{"videoId":"v3","playlistSetVideoId":"S3"},
         "flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Track"}]}}}],
         "fixedColumns":[{"musicResponsiveListItemFixedColumnRenderer":{"text":{"runs":[{"text":"3:32"}]}}}]}
        """#)
        let album = AlbumRef(id: "MPREb_a", name: "The Album")
        let artist = ArtistRef(id: "UCx", name: "Someone")
        let track = try #require(Renderers.track(item, context: ItemContext(album: album, artists: [artist])))
        #expect(track.trackNumber == 3 && track.duration == 212)
        #expect(track.album == album && track.artists == [artist] && !track.isVideo)
        #expect(Renderers.track(try json(#"{"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"No ID"}]}}}]}"#)) == nil)
    }

    @Test func readsTheExplicitBadgeAndSavesItOnlyWhenSet() throws {
        let item = try json(#"""
        {"playlistItemData":{"videoId":"v1"},"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Track"}]}}}],
         "badges":[{"musicInlineBadgeRenderer":{"icon":{"iconType":"MUSIC_EXPLICIT_BADGE"}}}]}
        """#)
        let track = try #require(Renderers.track(item))
        #expect(track.isExplicit)
        #expect(try JSONDecoder().decode(Track.self, from: JSONEncoder().encode(track)).isExplicit)
        let clean = try JSONEncoder().encode(Track(id: "v2", title: "Clean"))
        #expect(!String(decoding: clean, as: UTF8.self).contains("explicit"), "older builds decode it")
    }

    @Test func readsYouTubesAILabelOnlyWithItsIconAndEnglishText() throws {
        func tagged(_ badges: [(icon: String, label: String?)]) throws -> Bool {
            let list = badges.map { badge in
                let label = badge.label.map { #","label":{"runs":[{"text":"\#($0)"}]}"# } ?? ""
                return #"{"musicInlineBadgeRenderer":{"icon":{"iconType":"\#(badge.icon)"}\#(label)}}"#
            }
            let next = #"{"playerOverlays":{"playerOverlayRenderer":{"subtitleBadges":[\#(list.joined(separator: ","))]}}}"#
            return Renderers.isAITagged(next: try json(next))
        }
        #expect(try tagged([("INFO_OUTLINE", "AI")]))
        #expect(try tagged([("MUSIC_EXPLICIT_BADGE", nil), ("INFO_OUTLINE", "AI")]), "after the explicit badge")
        #expect(try !tagged([("MUSIC_EXPLICIT_BADGE", nil)]))
        #expect(!Renderers.isAITagged(next: try json(#"{"playerOverlays":{"playerOverlayRenderer":{}}}"#)))
        #expect(try !tagged([("INFO_OUTLINE", "KI")]), "asked in English, so another language is something else")
        #expect(try !tagged([("OTHER_BADGE", "AI")]), "the text alone isn't enough")
    }

    @Test func readsARowsLikeAndSavesItOnlyWhenSet() throws {
        func rating(_ status: String) throws -> Rating? {
            let row = try json(#"""
            {"playlistItemData":{"videoId":"TjsfgUkT0eg"},"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Track"}]}}}],
             "menu":{"menuRenderer":{"topLevelButtons":[{"buttonRenderer":{}},{"likeButtonRenderer":{"likeStatus":"\#(status)"}}]}}}
            """#)
            return Renderers.track(row)?.rating
        }
        #expect(try rating("LIKE") == .like)
        #expect(try rating("DISLIKE") == .dislike)
        #expect(try rating("INDIFFERENT") == Rating.none)
        let bare = try json(#"{"playlistItemData":{"videoId":"v1"},"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Track"}]}}}]}"#)
        #expect(Renderers.track(bare)?.rating == Rating.none, "no like button, no rating")
        let panel = try json(#"""
        {"videoId":"TjsfgUkT0eg","title":{"runs":[{"text":"Track"}]},
         "menu":{"menuRenderer":{"topLevelButtons":[{"likeButtonRenderer":{"likeStatus":"LIKE"}}]}}}
        """#)
        #expect(Renderers.queueTrack(panel, language: InnerTube.english)?.rating == .like, "a queue item's too")

        var track = Track(id: "v1", title: "Track")
        #expect(!String(decoding: try JSONEncoder().encode(track), as: UTF8.self).contains("rated"), "no rating, nothing saved")
        track.rating = .dislike
        #expect(try JSONDecoder().decode(Track.self, from: JSONEncoder().encode(track)).rating == .dislike)
    }

    @Test func composesCardSubtitlesAsYTMNative() throws {
        let album = try json(#"""
        {"flexColumns":[
          {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Next Level"}]}}},
          {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Single"},{"text":" • "},
            {"text":"aespa","navigationEndpoint":{"browseEndpoint":{"browseId":"UCaespa","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ARTIST"}}}}},
            {"text":" • "},{"text":"2021"}]}}}],
         "navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_n","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ALBUM"}}}}}
        """#)
        let card = try #require(Renderers.listCard(album))
        #expect(card.kind == .album && card.subtitle == "Single • aespa • 2021")

        let artist = try json(#"""
        {"title":{"runs":[{"text":"Test Shot Starfish"}]},"subtitle":{"runs":[{"text":"1.66K subscribers"}]},
         "navigationEndpoint":{"browseEndpoint":{"browseId":"UCt","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ARTIST"}}}}}
        """#)
        #expect(Renderers.twoRowCard(artist)?.subtitle == "1.7K subscribers")

        let single = try json(#"""
        {"title":{"runs":[{"text":"One"}]},"subtitle":{"runs":[{"text":"2022"}]},
         "navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_o","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ALBUM"}}}}}
        """#)
        let context = ItemContext(artists: [ArtistRef(id: "UCx", name: "Someone")], albumType: .single)
        #expect(Renderers.twoRowCard(single, context: context)?.subtitle == "Single • Someone • 2022")

        let playlist = try json(#"""
        {"title":{"runs":[{"text":"Hits"}]},"subtitle":{"runs":[{"text":"Playlist"},{"text":" • "},{"text":"YouTube Music"},{"text":" • "},{"text":"53 songs"}]},
         "navigationEndpoint":{"browseEndpoint":{"browseId":"VLPLx","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_PLAYLIST"}}}}}
        """#)
        #expect(Renderers.twoRowCard(playlist)?.subtitle == "Playlist • 53 songs")
    }

    @Test func composesLocalisedCardSubtitles() throws {
        let ja = ItemContext(language: "ja")
        let jaAlbum = try json(#"""
        {"flexColumns":[
          {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"KICK BACK"}]}}},
          {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"シングル"},{"text":" • "},
            {"text":"米津玄師","navigationEndpoint":{"browseEndpoint":{"browseId":"UCyonezu","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ARTIST"}}}}},
            {"text":" • "},{"text":"2026年"}]}}}],
         "navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_kb","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ALBUM"}}}}}
        """#)
        #expect(Renderers.listCard(jaAlbum, context: ja)?.subtitle == "Single • 米津玄師 • 2026")

        let jaPlaylist = try json(#"""
        {"title":{"runs":[{"text":"J-Pop ヒット"}]},"subtitle":{"runs":[{"text":"YouTube Music"},{"text":" • "},{"text":"130 曲"}]},
         "navigationEndpoint":{"browseEndpoint":{"browseId":"VLPLjp","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_PLAYLIST"}}}}}
        """#)
        #expect(Renderers.twoRowCard(jaPlaylist, context: ja)?.subtitle == "Playlist • 130 songs")

        let jaArtist = try json(#"""
        {"title":{"runs":[{"text":"米津玄師"}]},"subtitle":{"runs":[{"text":"アーティスト"},{"text":" • "},{"text":"月間視聴者数: 5070万 人"}]},
         "navigationEndpoint":{"browseEndpoint":{"browseId":"UCyonezu","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ARTIST"}}}}}
        """#)
        #expect(Renderers.twoRowCard(jaArtist, context: ja)?.subtitle == "50.7M subscribers")

        let trArtist = try json(#"""
        {"title":{"runs":[{"text":"Tarkan"}]},"subtitle":{"runs":[{"text":"Sanatçı"},{"text":" • "},{"text":"42\u00A0B abone"}]},
         "navigationEndpoint":{"browseEndpoint":{"browseId":"UCtarkan","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ARTIST"}}}}}
        """#)
        #expect(Renderers.twoRowCard(trArtist, context: ItemContext(language: "tr"))?.subtitle == "42K subscribers")

        let dePlaylist = try json(#"""
        {"title":{"runs":[{"text":"Top Hits"}]},"subtitle":{"runs":[{"text":"YouTube Music"},{"text":" • "},{"text":"1.204 Titel"}]},
         "navigationEndpoint":{"browseEndpoint":{"browseId":"VLPLde","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_PLAYLIST"}}}}}
        """#)
        #expect(Renderers.twoRowCard(dePlaylist, context: ItemContext(language: "de"))?.subtitle == "Playlist • 1,204 songs")

        let deArtist = try json(#"""
        {"title":{"runs":[{"text":"Rammstein"}]},"subtitle":{"runs":[{"text":"Künstler"},{"text":" • "},{"text":"7,5\u00A0Mio. Abonnenten"}]},
         "navigationEndpoint":{"browseEndpoint":{"browseId":"UCramm","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ARTIST"}}}}}
        """#)
        #expect(Renderers.twoRowCard(deArtist, context: ItemContext(language: "de"))?.subtitle == "7.5M subscribers")

        let zhCompilation = try json(#"""
        {"title":{"runs":[{"text":"精选合辑"}]},"subtitle":{"runs":[{"text":"专辑"},{"text":" • "},{"text":"群星"},{"text":" • "},{"text":"2024"}]},
         "navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_zh","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ALBUM"}}}}}
        """#)
        #expect(Renderers.twoRowCard(zhCompilation, context: ItemContext(language: "zh-Hans"))?.subtitle == "Album • 2024")
        #expect(Renderers.unlinkedArtists([[try json(#"{"text":"群星"}"#)]], language: "zh-Hans").isEmpty)

        let program = try json(#"""
        {"title":{"runs":[{"text":"Mixtape"}]},"subtitle":{"runs":[{"text":"Album"},{"text":" • "},{"text":"Program"},{"text":" • "},{"text":"2024"}]},
         "navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_en","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ALBUM"}}}}}
        """#)
        let english = ItemContext(language: InnerTube.english)
        #expect(Renderers.twoRowCard(program, context: english)?.subtitle == "Album • Program • 2024", "another language's label is an English name")
        #expect(AlbumType(label: "Program", language: InnerTube.english) == nil)
        #expect(AlbumType(label: "Program", language: "tr") == .show)
        let audiobook = try json(#"""
        {"title":{"runs":[{"text":"Memoir"}]},"subtitle":{"runs":[{"text":"Audiobook"},{"text":" • "},{"text":"Jane Doe"},{"text":" • "},{"text":"2024"}]},
         "navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_ab","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ALBUM"}}}}}
        """#)
        #expect(Renderers.twoRowCard(audiobook, context: english)?.subtitle == "Audiobook • Jane Doe • 2024")
        let titel = [[try json(#"{"text":"Titel"}"#)], [try json(#"{"text":"Kraftklub"}"#)]]
        #expect(Renderers.unlinkedArtists(titel, language: "de").map(\.name) == ["Kraftklub"])
        #expect(Renderers.unlinkedArtists(titel, language: InnerTube.english).map(\.name) == ["Titel"])

        let deTop = try json(#"""
        {"musicCardShelfRenderer":{"title":{"runs":[{"text":"Rammstein"}]},
          "subtitle":{"runs":[{"text":"Künstler"},{"text":" • "},{"text":"59,8\u00A0Mio. Abonnenten"}]},
          "onTap":{"browseEndpoint":{"browseId":"UCramm","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ARTIST"}}}}}}
        """#)
        if case .cards(let top)? = Renderers.section(deTop, context: ItemContext(language: "de")) {
            #expect(top.cards.first?.subtitle == "59.8M subscribers")
        } else {
            Issue.record("expected top result card")
        }

        let jaTop = try json(#"""
        {"musicCardShelfRenderer":{"title":{"runs":[{"text":"米津玄師"}]},
          "subtitle":{"runs":[{"text":"アーティスト"},{"text":" • "},{"text":"5980万人"}]},
          "onTap":{"browseEndpoint":{"browseId":"UCyonezu","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ARTIST"}}}}}}
        """#)
        if case .cards(let top)? = Renderers.section(jaTop, context: ItemContext(language: "ja")) {
            #expect(top.cards.first?.subtitle == "59.8M subscribers")
        } else {
            Issue.record("expected top result card")
        }
    }

    @Test func skipsBuiltInPlaylists() throws {
        let liked = try json(#"""
        {"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Liked music"}]}}}],
         "navigationEndpoint":{"browseEndpoint":{"browseId":"VLLM","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_PLAYLIST"}}}}}
        """#)
        #expect(Renderers.listCard(liked) == nil)
    }

    @Test func tellsVideosByTheirType() throws {
        func isVideo(_ type: String) throws -> Bool? {
            Renderers.isVideo(type: Renderers.musicVideoType(try json("{\(watchConfig(type))}")))
        }
        #expect(try isVideo("MUSIC_VIDEO_TYPE_UGC") == true)
        #expect(try isVideo("MUSIC_VIDEO_TYPE_OMV") == true)
        #expect(try isVideo("MUSIC_VIDEO_TYPE_ATV") == false)
        #expect(try isVideo("MUSIC_VIDEO_TYPE_PODCAST_EPISODE") == false, "an episode has no song version")
        #expect(Renderers.isVideo(type: Renderers.musicVideoType(try json("{}"))) == nil)
    }

    @Test func mapsEndpointsToRoutes() throws {
        func route(_ text: String) throws -> Route? { Renderers.route(try json(text)) }
        #expect(try route(#"{"browseEndpoint":{"browseId":"MPREb_x","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ALBUM"}}}}"#) == .album("MPREb_x"))
        #expect(try route(#"{"browseEndpoint":{"browseId":"VLPLx"}}"#) == .playlist("PLx"))
        #expect(try route(#"{"browseEndpoint":{"browseId":"UCx"}}"#) == .artist("UCx"))
        #expect(try route(#"{"browseEndpoint":{"browseId":"FEmusic_charts","params":"p"}}"#) == .charts)
        #expect(try route(#"{"browseEndpoint":{"browseId":"FEmusic_moods_and_genres_category","params":"g"}}"#) == .genre("g"))
        #expect(try route(#"{"browseEndpoint":{"browseId":"MPADUCx","params":"d"}}"#) == .browse(id: "MPADUCx", params: "d"))
        #expect(try route(#"{"searchEndpoint":{"query":"daft punk"}}"#) == .search("daft punk"))
        #expect(try route(#"{"watchEndpoint":{"videoId":"v"}}"#) == nil)
    }
}
