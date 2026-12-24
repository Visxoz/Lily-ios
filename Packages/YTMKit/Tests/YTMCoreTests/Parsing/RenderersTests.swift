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
        let byline = #"""
        {"text":"Song"},{"text":" • "},{"text":"aespa","navigationEndpoint":\#(browse("UCaespa", "MUSIC_PAGE_TYPE_ARTIST"))},
        {"text":" • "},{"text":"Girls - The 2nd Mini Album","navigationEndpoint":\#(browse("MPREb_g", "MUSIC_PAGE_TYPE_ALBUM"))},
        {"text":" • "},{"text":"4:01"}
        """#
        let item = try json(#"""
        {"flexColumnDisplayStyle":"MUSIC_RESPONSIVE_LIST_ITEM_FLEX_COLUMN_DISPLAY_STYLE_TWO_LINE_STACK",
         "thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[{"url":"https://i.ytimg.com/vi/x/a.jpg","width":120,"height":120}]}}},
         "flexColumns":[
          \#(column(#"{"text":"Girls","navigationEndpoint":{"watchEndpoint":{"videoId":"vid",\#(watchConfig("MUSIC_VIDEO_TYPE_ATV"))}}}"#)),
          \#(column(byline))]}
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
         "flexColumns":[\#(column(#"{"text":"Track"}"#))],
         "fixedColumns":[{"musicResponsiveListItemFixedColumnRenderer":{"text":{"runs":[{"text":"3:32"}]}}}]}
        """#)
        let album = AlbumRef(id: "MPREb_a", name: "The Album")
        let artist = ArtistRef(id: "UCx", name: "Someone")
        let track = try #require(Renderers.track(item, context: ItemContext(album: album, artists: [artist])))
        #expect(track.trackNumber == 3 && track.duration == 212)
        #expect(track.album == album && track.artists == [artist] && !track.isVideo)
        #expect(Renderers.track(try json(#"{"flexColumns":[\#(column(#"{"text":"No ID"}"#))]}"#)) == nil)
    }

    @Test func readsTheExplicitBadgeAndSavesItOnlyWhenSet() throws {
        let item = try json(#"""
        {"playlistItemData":{"videoId":"v1"},"flexColumns":[\#(column(#"{"text":"Track"}"#))],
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
            {"playlistItemData":{"videoId":"TjsfgUkT0eg"},"flexColumns":[\#(column(#"{"text":"Track"}"#))],
             "menu":{"menuRenderer":{"topLevelButtons":[{"buttonRenderer":{}},{"likeButtonRenderer":{"likeStatus":"\#(status)"}}]}}}
            """#)
            return Renderers.track(row)?.rating
        }
        #expect(try rating("LIKE") == .like)
        #expect(try rating("DISLIKE") == .dislike)
        #expect(try rating("INDIFFERENT") == Rating.none)
        let bare = try json(#"{"playlistItemData":{"videoId":"v1"},"flexColumns":[\#(column(#"{"text":"Track"}"#))]}"#)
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

    /// Bullet-separated runs, as subtitles list them
    private func runs(_ texts: [String]) -> String {
        texts.map { #"{"text":"\#($0)"}"# }.joined(separator: #",{"text":" • "},"#)
    }

    private func tileSubtitle(
        _ title: String, _ subtitle: [String], _ id: String, _ pageType: String, context: ItemContext = ItemContext()
    ) throws -> String? {
        let tile = try json(#"""
        {"title":{"runs":[{"text":"\#(title)"}]},"subtitle":{"runs":[\#(runs(subtitle))]},"navigationEndpoint":\#(browse(id, pageType))}
        """#)
        return Renderers.twoRowCard(tile, context: context)?.subtitle
    }

    private func topArtistSubtitle(_ name: String, _ subtitle: [String], _ id: String, language: String) throws -> String? {
        let shelf = try json(#"""
        {"musicCardShelfRenderer":{"title":{"runs":[{"text":"\#(name)"}]},"subtitle":{"runs":[\#(runs(subtitle))]},
          "onTap":\#(browse(id, "MUSIC_PAGE_TYPE_ARTIST"))}}
        """#)
        guard case .cards(let top)? = Renderers.section(shelf, context: ItemContext(language: language)) else { return nil }
        return top.cards.first?.subtitle
    }

    @Test func composesCardSubtitles() throws {
        let byline = #"""
        {"text":"Single"},{"text":" • "},{"text":"aespa","navigationEndpoint":\#(browse("UCaespa", "MUSIC_PAGE_TYPE_ARTIST"))},
        {"text":" • "},{"text":"2021"}
        """#
        let album = try json(#"""
        {"flexColumns":[\#(column(#"{"text":"Next Level"}"#)),\#(column(byline))],
         "navigationEndpoint":\#(browse("MPREb_n", "MUSIC_PAGE_TYPE_ALBUM"))}
        """#)
        let card = try #require(Renderers.listCard(album))
        #expect(card.kind == .album && card.subtitle == "Single • aespa • 2021")

        #expect(try tileSubtitle("Test Shot Starfish", ["1.66K subscribers"], "UCt", "MUSIC_PAGE_TYPE_ARTIST") == "1.7K subscribers")
        let context = ItemContext(artists: [ArtistRef(id: "UCx", name: "Someone")], albumType: .single)
        #expect(try tileSubtitle("One", ["2022"], "MPREb_o", "MUSIC_PAGE_TYPE_ALBUM", context: context) == "Single • Someone • 2022")
        #expect(try tileSubtitle("Hits", ["Playlist", "YouTube Music", "53 songs"], "VLPLx", "MUSIC_PAGE_TYPE_PLAYLIST") == "Playlist • 53 songs")
    }

    @Test func composesLocalisedCardSubtitles() throws {
        let ja = ItemContext(language: "ja")
        let byline = #"""
        {"text":"シングル"},{"text":" • "},{"text":"米津玄師","navigationEndpoint":\#(browse("UCyonezu", "MUSIC_PAGE_TYPE_ARTIST"))},
        {"text":" • "},{"text":"2026年"}
        """#
        let jaAlbum = try json(#"""
        {"flexColumns":[\#(column(#"{"text":"KICK BACK"}"#)),\#(column(byline))],
         "navigationEndpoint":\#(browse("MPREb_kb", "MUSIC_PAGE_TYPE_ALBUM"))}
        """#)
        #expect(Renderers.listCard(jaAlbum, context: ja)?.subtitle == "Single • 米津玄師 • 2026")

        #expect(try tileSubtitle("J-Pop ヒット", ["YouTube Music", "130 曲"], "VLPLjp", "MUSIC_PAGE_TYPE_PLAYLIST", context: ja) == "Playlist • 130 songs")
        #expect(try tileSubtitle("米津玄師", ["アーティスト", "月間視聴者数: 5070万 人"], "UCyonezu", "MUSIC_PAGE_TYPE_ARTIST", context: ja) == "50.7M subscribers")

        let tr = ItemContext(language: "tr")
        #expect(try tileSubtitle("Tarkan", ["Sanatçı", #"42\u00A0B abone"#], "UCtarkan", "MUSIC_PAGE_TYPE_ARTIST", context: tr) == "42K subscribers")

        let de = ItemContext(language: "de")
        #expect(try tileSubtitle("Top Hits", ["YouTube Music", "1.204 Titel"], "VLPLde", "MUSIC_PAGE_TYPE_PLAYLIST", context: de) == "Playlist • 1,204 songs")
        #expect(try tileSubtitle("Rammstein", ["Künstler", #"7,5\u00A0Mio. Abonnenten"#], "UCramm", "MUSIC_PAGE_TYPE_ARTIST", context: de) == "7.5M subscribers")

        let zh = ItemContext(language: "zh-Hans")
        #expect(try tileSubtitle("精选合辑", ["专辑", "群星", "2024"], "MPREb_zh", "MUSIC_PAGE_TYPE_ALBUM", context: zh) == "Album • 2024")
        #expect(Renderers.unlinkedArtists([[try json(#"{"text":"群星"}"#)]], language: "zh-Hans").isEmpty)

        let english = ItemContext(language: InnerTube.english)
        let program = try tileSubtitle("Mixtape", ["Album", "Program", "2024"], "MPREb_en", "MUSIC_PAGE_TYPE_ALBUM", context: english)
        #expect(program == "Album • Program • 2024", "another language's label is an English name")
        #expect(AlbumType(label: "Program", language: InnerTube.english) == nil)
        #expect(AlbumType(label: "Program", language: "tr") == .show)
        let audiobook = try tileSubtitle("Memoir", ["Audiobook", "Jane Doe", "2024"], "MPREb_ab", "MUSIC_PAGE_TYPE_ALBUM", context: english)
        #expect(audiobook == "Audiobook • Jane Doe • 2024")
        let titel = [[try json(#"{"text":"Titel"}"#)], [try json(#"{"text":"Kraftklub"}"#)]]
        #expect(Renderers.unlinkedArtists(titel, language: "de").map(\.name) == ["Kraftklub"])
        #expect(Renderers.unlinkedArtists(titel, language: InnerTube.english).map(\.name) == ["Titel"])

        #expect(try topArtistSubtitle("Rammstein", ["Künstler", #"59,8\u00A0Mio. Abonnenten"#], "UCramm", language: "de") == "59.8M subscribers")
        #expect(try topArtistSubtitle("米津玄師", ["アーティスト", "5980万人"], "UCyonezu", language: "ja") == "59.8M subscribers")
    }

    @Test func skipsBuiltInPlaylists() throws {
        let liked = try json(#"""
        {"flexColumns":[\#(column(#"{"text":"Liked music"}"#))],
         "navigationEndpoint":\#(browse("VLLM", "MUSIC_PAGE_TYPE_PLAYLIST"))}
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
        #expect(try route(browse("MPREb_x", "MUSIC_PAGE_TYPE_ALBUM")) == .album("MPREb_x"))
        #expect(try route(#"{"browseEndpoint":{"browseId":"VLPLx"}}"#) == .playlist("PLx"))
        #expect(try route(#"{"browseEndpoint":{"browseId":"UCx"}}"#) == .artist("UCx"))
        #expect(try route(#"{"browseEndpoint":{"browseId":"FEmusic_charts","params":"p"}}"#) == .charts)
        #expect(try route(#"{"browseEndpoint":{"browseId":"FEmusic_moods_and_genres_category","params":"g"}}"#) == .genre("g"))
        #expect(try route(#"{"browseEndpoint":{"browseId":"MPADUCx","params":"d"}}"#) == .browse(id: "MPADUCx", params: "d"))
        #expect(try route(#"{"searchEndpoint":{"query":"daft punk"}}"#) == .search("daft punk"))
        #expect(try route(#"{"watchEndpoint":{"videoId":"v"}}"#) == nil)
    }
}
