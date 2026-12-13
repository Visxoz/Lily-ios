import Foundation
import Testing
@testable import YTMCore

// Cut from signed-out answers, names invented
@Suite struct EpisodeTests {
    private let episodeWatch = watchConfig("MUSIC_VIDEO_TYPE_PODCAST_EPISODE")

    private var show: String {
        #"{"text":"Quiet Hours","navigationEndpoint":\#(browse("MPSPPLquiet", "MUSIC_PAGE_TYPE_PODCAST_SHOW_DETAIL_PAGE"))}"#
    }

    private var title: String {
        #"{"text":"The Lighthouse Keepers","navigationEndpoint":\#(browse("MPEDep1", "MUSIC_PAGE_TYPE_NON_MUSIC_AUDIO_TRACK_PAGE"))}"#
    }

    private func row(_ columns: [String], fixed: String = "") -> String {
        #"""
        {"musicResponsiveListItemRenderer":{
          "thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[{"url":"https://i.ytimg.com/vi/ep1/hqdefault.jpg","width":400,"height":225}]}}},
          "overlay":{"musicItemThumbnailOverlayRenderer":{"content":{"musicPlayButtonRenderer":{"playNavigationEndpoint":{"watchEndpoint":{"videoId":"ep1",\#(episodeWatch)}}}}}},
          "flexColumns":[\#(columns.joined(separator: ","))],\#(fixed)
          "playlistItemData":{"videoId":"ep1"}}}
        """#
    }

    private func track(_ text: String) throws -> Track {
        guard case .track(let track)? = Renderers.item(try json(text)) else { throw YTMError(.notFound, "no track") }
        return track
    }

    @Test func readsSearchedEpisodesWithTheirShowAndDate() throws {
        let episode = try track(row([column(title), column(#"{"text":"Nov 17"},{"text":" • "},\#(show)"#)]))
        #expect(episode.id == "ep1" && episode.title == "The Lighthouse Keepers")
        #expect(episode.artists == [ArtistRef(id: nil, name: "Quiet Hours")], "the show, which is no artist page")
        #expect(episode.episode == "Nov 17" && episode.isEpisode && episode.byline == "Nov 17 • Quiet Hours")
        #expect(episode.duration == nil && episode.album == nil && !episode.isVideo)
        #expect(episode.showId == "PLquiet", "Go to podcast's")
    }

    @Test func takesItsAuthorWithoutAShow() throws {
        let author = #"{"text":"Harbour Radio","navigationEndpoint":\#(browse("UCharbour", "MUSIC_PAGE_TYPE_ARTIST"))}"#
        let episode = try track(row([column(title), column(author), column(#"{"text":"Jun 13, 2024"}"#)]))
        #expect(episode.artists == [ArtistRef(id: "UCharbour", name: "Harbour Radio")], "linked as an artist in a playlist")
        #expect(episode.episode == "Jun 13, 2024" && episode.showId == nil && episode.byline == "Jun 13, 2024 • Harbour Radio")
    }

    @Test func leavesTheTypeAndLengthOutOfTheDate() throws {
        let details = #"{"text":"Episode"},{"text":" • "},{"text":"Nov 22"},{"text":" • "},\#(show),{"text":" • "},{"text":"58:20"}"#
        let episode = try track(row([column(title), column(details)]))
        #expect(episode.episode == "Nov 22" && episode.duration == 3500)
    }

    @Test func tellsAListOfEpisodesFromSongs() {
        let episode = Track(id: "e", title: "Episode", episode: "")
        let song = Track(id: "s", title: "Song")
        #expect([episode, episode].areEpisodes)
        #expect(![episode, song].areEpisodes && ![song, episode].areEpisodes, "one song makes it songs")
        #expect(![Track]().areEpisodes)
        #expect(Formatting.playlistMeta(count: 30, tracks: [episode, song]) == "30 songs")
    }

    @Test func keepsTheEpisodeMarkOnDisk() throws {
        let episode = Track(id: "e", title: "Episode", episode: "")
        let again = try JSONDecoder().decode(Track.self, from: JSONEncoder().encode(episode))
        #expect(again.isEpisode && again.episode == "")
    }

    @Test func keepsItsShowOnDiskWhereKnown() throws {
        let episode = Track(id: "e", title: "Episode", episode: "", showId: "PLquiet")
        #expect(try JSONDecoder().decode(Track.self, from: JSONEncoder().encode(episode)).showId == "PLquiet")
        let older = try JSONDecoder().decode(Track.self, from: Data(#"{"id":"e","title":"Episode","artists":[],"isVideo":false,"episode":""}"#.utf8))
        #expect(older.isEpisode && older.showId == nil, "saved before shows were")
        let song = String(decoding: try JSONEncoder().encode(Track(id: "s", title: "Song")), as: UTF8.self)
        #expect(!song.contains("showId"))
    }

    @Test func readsAShowsRowsWithTheirExactLength() throws {
        let fixed = #""fixedColumns":[{"musicResponsiveListItemFixedColumnRenderer":{"text":{"runs":[{"text":"1:13:30"}]}}}],"#
        let episode = try track(row([column(title), column(show), column(#"{"text":"Nov 26, 2026"}"#)], fixed: fixed))
        #expect(episode.duration == 4410)
        #expect(episode.episode == "Nov 26, 2026" && episode.artistNames == "Quiet Hours")
        #expect(episode.published == Date(timeIntervalSince1970: 1_795_651_200), "Nov 26, 2026 at midnight GMT")
        #expect(Formatting.playlistMeta(count: 120, tracks: [episode]) == "120 episodes • 1 hr 14 min")
    }

    @Test func datesEpisodesToTheDay() throws {
        var gmt = Calendar(identifier: .gregorian)
        gmt.timeZone = .gmt
        let now = try #require(gmt.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 15)))
        func day(_ year: Int, _ month: Int, _ day: Int) -> Date? { gmt.date(from: DateComponents(year: year, month: month, day: day)) }
        #expect(Formatting.episodeDay("Nov 26, 2025", now: now) == day(2025, 11, 26))
        #expect(Formatting.episodeDay("Mar 2", now: now) == day(2026, 3, 2), "yearless is this year's")
        #expect(Formatting.episodeDay("Dec 30", now: now) == day(2025, 12, 30), "else last year's when still to come")
        #expect(Formatting.episodeDay("2d ago", now: now) == day(2026, 3, 8) && Formatting.episodeDay("5h ago", now: now) == day(2026, 3, 10), "an age counts back to its day")
        for other in ["58:20", "24 min", "5m ago", "Episode", "267K views", ""] {
            #expect(Formatting.episodeDay(other, now: now) == nil, "\(other)")
        }
    }

    @Test func sortsAShowByDayOnceWhole() {
        func episode(_ id: String, _ day: Double?) -> Track {
            var track = Track(id: id, title: id, episode: "")
            track.published = day.map { Date(timeIntervalSince1970: $0 * 86_400) }
            return track
        }
        let tracks = [episode("b", 2), episode("undated", nil), episode("c", 3), episode("a", 1), episode("c2", 3)]
        let page = Page(header: PageHeader(title: "Quiet Hours"), sections: [Section.tracks("", tracks, mode: .section)].compactMap(\.self))
        #expect(page.episodes(oldestFirst: false).headerTracks.map(\.id) == ["c", "undated", "c2", "b", "a"], "undated keeps its place, ties YouTube's order")
        #expect(page.episodes(oldestFirst: true).headerTracks.map(\.id) == ["a", "undated", "b", "c", "c2"])
        var loading = page
        loading.more = .tracks(token: "next", seen: [], fetched: tracks.count)
        #expect(loading.episodes(oldestFirst: true) == loading, "a part-loaded list would reshuffle with every batch")
        let long = (0..<YTMusic.playlistLimit).map { episode("e\($0)", Double($0)) }
        var full = Page(header: PageHeader(title: "Quiet Hours", playlistId: "PLshow"), sections: [Section.tracks("", long, mode: .section)].compactMap(\.self))
        #expect(full.sortsOldestFirst && full.episodes(oldestFirst: true).headerTracks.first?.id == "e0", "a show of 500 episodes or more still loads whole")
        full.header?.count = YTMusic.cap(for: "PLshow")
        #expect(!full.sortsOldestFirst && full.episodes(oldestFirst: true).headerTracks.first?.id == "e\(YTMusic.playlistLimit - 1)", "past the cap the oldest never loaded")
    }

    @Test func leavesListenedEpisodesOff() {
        let tracks = ["a", "b", "c"].map { Track(id: $0, title: $0, episode: "") }
        let page = Page(header: PageHeader(title: "Quiet Hours"), sections: [Section.tracks("", tracks, mode: .section)].compactMap(\.self))
        #expect(page.leavingOut(listened: ["b"]).headerTracks.map(\.id) == ["a", "c"])
        #expect(page.leavingOut(listened: ["x"]) == page)
        #expect(page.leavingOut(listened: ["a", "b", "c"]).sections.count == 1, "kept though emptied")
    }

    @Test func podcastsPageLeadsWithEpisodesLeftPartWay() throws {
        func episode(_ id: String, _ day: Double) -> Track {
            var track = Track(id: id, title: id, episode: "")
            track.published = Date(timeIntervalSince1970: day * 86_400)
            return track
        }
        let (old, heard, started, newest) = (episode("old", 1), episode("heard", 3), episode("started", 4), episode("newest", 5))
        let shows = try #require(Section.cards("Your shows", [Card(kind: .podcast, id: "PLquiet", title: "Quiet Hours")], layout: .grid))
        let new = try #require(Section.tracks("New episodes", [old, heard, started, newest], mode: .section))
        let page = Page(header: PageHeader(title: "Podcasts"), sections: [new, shows])
        let arranged = page.withEpisodes(started: [started], listened: ["heard"])
        #expect(arranged.sections == [
            .tracks(TrackSection(title: "Continue listening", tracks: [started], mode: .section)),
            .tracks(TrackSection(title: "New episodes", tracks: [newest, old], mode: .section)),
            shows,
        ], "newest first, listened and leading ones left out")
        let many = Page(sections: [.tracks(TrackSection(title: "New episodes", tracks: (0..<12).map { episode("e\($0)", Double($0)) }, mode: .section))])
        #expect(many.withEpisodes(started: [], listened: []).sections.first?.more == .playlist(BuiltInPlaylist.newEpisodes), "cut, the rest a tap away")
        #expect(page.withEpisodes(started: [], listened: ["old", "heard", "started", "newest"]).sections == [shows], "an emptied list goes")
        #expect(LibraryList(shows, on: .libraryPodcasts) == .podcasts && LibraryList(new, on: .libraryPodcasts) == nil, "only the shows sort")
    }

    @Test func hidingPodcastsLeavesShowsAndEpisodesOff() {
        let song = Track(id: "s", title: "")
        let episode = Track(id: "e", title: "", episode: "")
        let page = Page(sections: [
            .cards(CardSection(title: "Speed dial", cards: [
                Card(song: song), Card(song: episode), Card(kind: .podcast, id: "p", title: "Show"),
                Card(kind: .playlist, id: BuiltInPlaylist.episodesForLater, title: "Episodes for later"),
                Card(kind: .playlist, id: BuiltInPlaylist.newEpisodes, title: "New episodes"),
            ], layout: .speedDial)),
            .tracks(TrackSection(title: "Episodes", tracks: [episode], mode: .section)),
            .cards(CardSection(title: LibraryList.podcasts.title, cards: [Card(kind: .playlist, id: "x", title: "Later")], layout: .grid)),
        ])
        let home = page.leavingOutPodcasts(on: .home).sections
        #expect(home.count == 2 && home[0] == .cards(CardSection(title: "Speed dial", cards: [Card(song: song)], layout: .speedDial)), "an emptied list goes")
        #expect(page.leavingOutPodcasts(on: .library).sections.count == 1, "Library's Podcasts go whole, playlists too")
        let none = Page(sections: [.tracks(TrackSection(title: "", tracks: [song], mode: .section))])
        #expect(none.leavingOutPodcasts(on: .home) == none)
    }

    @Test func readsMultiRowEpisodesLeavingTheirLengthToTheStream() throws {
        let item = #"""
        {"musicMultiRowListItemRenderer":{
          "thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[{"url":"https://i.ytimg.com/vi/ep2/hqdefault.jpg","width":400,"height":225}]}}},
          "onTap":{"watchEndpoint":{"videoId":"ep2",\#(episodeWatch)}},
          "title":{"runs":[{"text":"Tides and Lanterns"}]},
          "subtitle":{"runs":[{"text":"267K views"},{"text":" • "},{"text":"1d ago"}]},
          "secondTitle":{"runs":[\#(show)]},
          "playbackProgress":{"musicPlaybackProgressRenderer":{"durationText":{"runs":[{"text":" • "},{"text":"4 hr 28 min"}]}}}}}
        """#
        let episode = try track(item)
        #expect(episode.id == "ep2" && episode.title == "Tides and Lanterns")
        #expect(episode.episode == "1d ago • 4 hr 28 min", "the rounded length goes with the date")
        #expect(episode.duration == nil && episode.artistNames == "Quiet Hours" && episode.showId == "PLquiet")
        #expect(episode.published == Formatting.episodeDay("1d ago") && episode.published != nil, "New episodes sort by it")
        #expect(Renderers.episode(try json(#"{"title":{"runs":[{"text":"No ID"}]}}"#)) == nil)
        // As Episodes for later lists them
        var seen = Set<String>()
        #expect(Renderers.playlistRows([try json(item)], seen: &seen).tracks.map(\.id) == ["ep2"])
    }

    @Test func readsLocalisedJapaneseEpisodes() throws {
        var gmt = Calendar(identifier: .gregorian)
        gmt.timeZone = .gmt
        let dec8 = try #require(gmt.date(from: DateComponents(year: 2026, month: 12, day: 8)))
        let ja = ItemContext(language: "ja")

        let multiRow = #"""
        {"musicMultiRowListItemRenderer":{
          "onTap":{"watchEndpoint":{"videoId":"epja1",\#(episodeWatch)}},
          "title":{"runs":[{"text":"深夜ラジオ"}]},
          "subtitle":{"runs":[{"text":"4.2万回視聴"},{"text":" • "},{"text":"7 時間前"}]},
          "secondTitle":{"runs":[\#(show)]},
          "playbackProgress":{"musicPlaybackProgressRenderer":{"durationText":{"runs":[{"text":" • "},{"text":"25 分"}]}}}}}
        """#
        guard case .track(let multi)? = Renderers.item(try json(multiRow), context: ja) else {
            Issue.record("expected a multi-row episode")
            return
        }
        #expect(multi.id == "epja1" && multi.episode == "7 時間前 • 25 分")
        #expect(multi.published != nil)

        let reversed = #"""
        {"musicMultiRowListItemRenderer":{
          "onTap":{"watchEndpoint":{"videoId":"epja2",\#(episodeWatch)}},
          "title":{"runs":[{"text":"深夜ラジオ 2"}]},
          "subtitle":{"runs":[{"text":"7 時間前"},{"text":" • "},{"text":"4.2万回視聴"}]},
          "secondTitle":{"runs":[\#(show)]},
          "playbackProgress":{"musicPlaybackProgressRenderer":{"durationText":{"runs":[{"text":" • "},{"text":"25 分"}]}}}}}
        """#
        guard case .track(let skipped)? = Renderers.item(try json(reversed), context: ja) else {
            Issue.record("expected a multi-row episode")
            return
        }
        #expect(skipped.episode == "7 時間前 • 25 分" && skipped.published != nil)

        let playlistRow = row([column(title), column(show), column(#"{"text":"エピソード"},{"text":" • "},{"text":"2026/12/08"}"#)])
        guard case .track(let listed)? = Renderers.item(try json(playlistRow), context: ja) else {
            Issue.record("expected a playlist episode")
            return
        }
        #expect(listed.episode == "2026/12/08" && listed.published == dec8)
    }

    @Test func showsOpenAsPodcastsByTheirPlaylist() throws {
        let card = try #require(Renderers.listCard(try json(#"""
        {"flexColumns":[\#(column(#"{"text":"Quiet Hours"}"#)),
           \#(column(#"{"text":"Harbour Radio","navigationEndpoint":\#(browse("UCharbour", "MUSIC_PAGE_TYPE_USER_CHANNEL"))}"#))],
         "navigationEndpoint":\#(browse("MPSPPLquiet", "MUSIC_PAGE_TYPE_PODCAST_SHOW_DETAIL_PAGE"))}
        """#)))
        #expect(card.kind == .podcast && card.id == "PLquiet" && card.route == .podcast("PLquiet"))
        #expect(card.subtitle == "Podcast • Harbour Radio")
        #expect(Renderers.route(try json(browse("FEmusic_library_non_music_audio_list", "MUSIC_PAGE_TYPE_UNKNOWN"))) == .libraryPodcasts)
        #expect(Route.podcast("PLquiet").link == "https://music.youtube.com/playlist?list=PLquiet")
    }

    @Test func headsAShowWithItsOwnPageAndItsPlaylistsCount() throws {
        let response = try json(#"""
        {"contents":{"twoColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[
          {"musicResponsiveHeaderRenderer":{
            "title":{"runs":[{"text":"Quiet Hours"}]},
            "straplineTextOne":{"runs":[{"text":"Harbour Radio"}]},
            "description":{"musicDescriptionShelfRenderer":{"description":{"runs":[{"text":"Stories told after dark."}]}}},
            "thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[{"url":"https://i.ytimg.com/pl_c/PLquiet/studio_square_thumbnail.jpg","width":544,"height":544}]}}},
            "buttons":[{"toggleButtonRenderer":{"isToggled":false,"defaultNavigationEndpoint":{"modalEndpoint":{}}}}]}}]}}}}]}}}
        """#)
        var episodes = PageHeader(label: "Playlist", title: "Quiet Hours", meta: "120 episodes")
        episodes.count = 120
        let header = try #require(Renderers.podcastHeader(response, id: "PLquiet", episodes: episodes))
        #expect(header.label == "Podcast" && header.title == "Quiet Hours" && header.subtitle == "Harbour Radio")
        #expect(header.description == "Stories told after dark." && header.thumbnail != nil)
        #expect(header.playlistId == "PLquiet" && header.meta == "120 episodes" && header.count == 120)
        #expect(header.saved == nil, "signed out, the button only asks to sign in")
        #expect(header.radioId == nil, "a show starts no radio")
        #expect(Renderers.podcastHeader(try json("{}"), id: "PLquiet", episodes: nil) == nil, "the playlist's header stands in")
    }

    @Test func episodesForLaterStartsNoRadio() throws {
        let page = try Renderers.playlistPage(try json(#"{"header":{"musicResponsiveHeaderRenderer":{"title":{"runs":[{"text":"Episodes for later"}]}}}}"#), id: "SE")
        #expect(page.header?.radioId == nil, "even empty")
        #expect(!Card(kind: .playlist, id: "SE", title: "Episodes for later").seedsRadio)
        #expect(!Card(kind: .podcast, id: "PLquiet", title: "Quiet Hours").seedsRadio)
        #expect(Card(kind: .playlist, id: "PLmix", title: "Mix").seedsRadio)
    }
}
