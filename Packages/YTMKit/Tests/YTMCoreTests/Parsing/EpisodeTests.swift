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
        #expect(Formatting.playlistMeta(count: 120, tracks: [episode]) == "120 episodes • 1 hr 14 min")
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
        #expect(Renderers.episode(try json(#"{"title":{"runs":[{"text":"No ID"}]}}"#)) == nil)
        // As Episodes for later lists them
        var seen = Set<String>()
        #expect(Renderers.playlistRows([try json(item)], seen: &seen).tracks.map(\.id) == ["ep2"])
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
