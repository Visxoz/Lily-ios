import Foundation
import Testing
@testable import YTMCore

private let mixTile = #"""
{"musicTwoRowItemRenderer":{"title":{"runs":[{"text":"My Mix 1"}]},"subtitle":{"runs":[{"text":"Juice WRLD, MXZI"}]},
  "navigationEndpoint":{"browseEndpoint":{"browseId":"VLRDTMAK5uy_a","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_PLAYLIST"}}}}}}
"""#

private func carousel(_ title: String, _ items: [String]) -> String {
    #"{"musicCarouselShelfRenderer":{"header":{"musicCarouselShelfBasicHeaderRenderer":{"title":{"runs":[{"text":"\#(title)"}]}}},"contents":[\#(items.joined(separator: ","))]}}"#
}

@Suite struct HomeFeedTests {
    @Test func readsCarouselsAndCapsLists() throws {
        let page = try json(#"""
        {"contents":{"singleColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{
          "contents":[\#(carousel("Quick picks", (1...12).map(row))),
            {"musicTastebuilderShelfRenderer":{"primaryText":{"runs":[{"text":"Tell us what you like"}]}}},
            \#(carousel("Mixed for you", [mixTile]))],
          "continuations":[{"nextContinuationData":{"continuation":"TOKEN"}}]}}}}]}}}
        """#)
        let (sections, next) = try HomeFeed.firstPage(page)
        #expect(next == "TOKEN")
        #expect(sections.map(\.title) == ["Song mixes", "Mixed for you"], "the taste picker is skipped, Quick picks is Song mixes' older name")
        guard case .tracks(let picks) = sections[0], case .cards(let mixes) = sections[1] else {
            Issue.record("expected a track list then a card row")
            return
        }
        #expect(picks.tracks.map(\.id) == (1...HomeFeed.listLimit).map { "v\($0)" })
        #expect(mixes.layout == .carousel && mixes.cards[0].subtitle == "Juice WRLD, MXZI", "subtitles as YouTube words them")
    }

    @Test func knowsShelvesByWhatTheyHoldNotTheirTitles() throws {
        let radioRow = #"{"musicResponsiveListItemRenderer":{"flexColumns":[\#(column(#"{"text":"Song","navigationEndpoint":{"watchEndpoint":{"videoId":"r1","playlistId":"RDAMVMr1","params":"wAEB"}}}"#))]}}"#
        let mixes = #"{"musicCarouselShelfRenderer":{"header":{"musicCarouselShelfBasicHeaderRenderer":{"title":{"runs":[{"text":"Your mixes","navigationEndpoint":{"browseEndpoint":{"browseId":"FEmusic_mixed_for_you"}}}]}}},"contents":[\#(mixTile)]}}"#
        let page = try json(#"""
        {"continuationContents":{"sectionListContinuation":{"contents":[
          \#(carousel("Covers and remixes", [row(1)])), \#(carousel("Start radio from a song", [radioRow])), \#(mixes),
          \#(carousel("Trending songs for you", [radioRow]))]}}}
        """#)
        #expect(
            HomeFeed.nextPage(page).sections.map(\.title)
                == ["Covers and remixes", "Song mixes", "Mixed for you", "Trending songs for you"],
            "a list whose songs each start a radio is Song mixes, one whose More opens a known page takes its title"
        )
    }

    @Test func readsSongListsAndGridsAmongTheCarousels() throws {
        let page = try json(#"""
        {"contents":{"singleColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{
          "contents":[{"musicShelfRenderer":{"title":{"runs":[{"text":"Songs for you"}]},"contents":[\#(row(1)),\#(row(2))]}},
            {"gridRenderer":{"header":{"gridHeaderRenderer":{"title":{"runs":[{"text":"Your tiles"}]}}},"items":[\#(mixTile)]}},
            {"musicCardShelfRenderer":{"title":{"runs":[{"text":"Not a shelf of the feed"}]}}}]}}}}]}}}
        """#)
        let sections = try HomeFeed.firstPage(page).sections
        #expect(sections.map(\.title) == ["Songs for you", "Your tiles"])
        guard case .tracks(let songs) = sections[0], case .cards(let tiles) = sections[1] else {
            Issue.record("expected a track list then a card grid")
            return
        }
        #expect(songs.tracks.map(\.id) == ["v1", "v2"])
        #expect(tiles.layout == .grid)
    }

    @Test func countsOnlyOfficialMusicVideosAsVideos() throws {
        func tile(_ id: String, _ type: String) -> String {
            #"{"musicTwoRowItemRenderer":{"title":{"runs":[{"text":"\#(id)"}]},"navigationEndpoint":{"watchEndpoint":{"videoId":"\#(id)","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"\#(type)"}}}}}}"#
        }
        let wideRow = #"""
        {"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"w"},
          "thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[{"url":"https://i.ytimg.com/vi/w/a.jpg","width":400,"height":225}]}}},
          "flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Wide"}]}}}]}}
        """#
        let page = try json(#"""
        {"contents":{"singleColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{
          "contents":[\#(carousel("Listen again", [tile("omv", "MUSIC_VIDEO_TYPE_OMV"), tile("ugc", "MUSIC_VIDEO_TYPE_UGC")])),
            \#(carousel("Quick picks", [wideRow]))]}}}}]}}}
        """#)
        let sections = try HomeFeed.firstPage(page).sections
        guard sections.count == 2, case .cards(let tiles) = sections[0], case .tracks(let rows) = sections[1] else {
            Issue.record("expected a card row then a track list")
            return
        }
        #expect(tiles.cards.map { $0.track?.isVideo } == [true, false], "uploads play as they are")
        #expect(rows.tracks.map(\.isVideo) == [false], "no type on Home is no video, whatever the thumbnail")
        let elsewhere = try #require(Renderers.track(try json(wideRow)["musicResponsiveListItemRenderer"]))
        #expect(elsewhere.isVideo, "off Home, a wide thumbnail still marks a video")
    }

    @Test func readsContinuationPages() throws {
        let page = try json(#"""
        {"continuationContents":{"sectionListContinuation":{"contents":[\#(carousel("Mixed for you", [mixTile]))],
          "continuations":[{"nextContinuationData":{"continuation":""}}]}}}
        """#)
        let (sections, next) = HomeFeed.nextPage(page)
        #expect(sections.count == 1)
        #expect(next == nil, "an empty token ends the feed")
    }

    @Test func rejectsOtherPages() throws {
        #expect(throws: YTMError.self) { try HomeFeed.firstPage(try json("{}")) }
        let (sections, next) = HomeFeed.nextPage(try json("{}"))
        #expect(sections.isEmpty && next == nil)
    }

    @Test func retriesOnlyRefusals() {
        #expect(HomeFeed.isRefusal(YTMError(.http, "Invalid argument", status: 400)))
        #expect(!HomeFeed.isRefusal(YTMError(.http, "Unauthorised", status: 401)))
        #expect(!HomeFeed.isRefusal(YTMError(.network, "Offline")))
        #expect(!HomeFeed.isRefusal(CancellationError()))
        #expect(HomeFeed.retryDelay(after: 2) == .milliseconds(600))
    }

    @Test func asksHomeAgainAfterABlipBeforeTheSavedFeed() {
        let offline = YTMError(.network, "You're offline.")
        #expect(HomeFeed.asksAgain(after: offline, attempt: 1, elapsed: .zero))
        #expect(HomeFeed.asksAgain(after: YTMError(.parse, "Odd shape"), attempt: 3, elapsed: .seconds(5)))
        #expect(!HomeFeed.asksAgain(after: offline, attempt: HomeFeed.attempts, elapsed: .zero), "attempts used up")
        #expect(!HomeFeed.asksAgain(after: offline, attempt: 1, elapsed: .seconds(20)), "out of time")
        #expect(!HomeFeed.asksAgain(after: YTMError(status: 503), attempt: 1, elapsed: .zero), "already retried lower down")
        #expect(!HomeFeed.asksAgain(after: CancellationError(), attempt: 1, elapsed: .zero))
    }

    @Test func showsListenAgainAsSpeedDial() throws {
        let listenAgain = #"{"musicCarouselShelfRenderer":{"header":{"musicCarouselShelfBasicHeaderRenderer":{"title":{"runs":[{"text":"Listen again","navigationEndpoint":{"browseEndpoint":{"browseId":"FEmusic_listen_again"}}}]}}},"contents":[\#(mixTile)]}}"#
        let page = try json(#"{"continuationContents":{"sectionListContinuation":{"contents":[\#(listenAgain),\#(carousel("Mixed for you", [mixTile]))]}}}"#)
        let sections = HomeFeed.nextPage(page).sections
        guard case .cards(let dial) = sections[0], case .cards(let mixes) = sections[1] else {
            Issue.record("expected two card shelves")
            return
        }
        #expect(dial.title == "Speed dial" && dial.layout == .speedDial)
        #expect(mixes.layout == .carousel)
        let unlinked = try json(#"{"continuationContents":{"sectionListContinuation":{"contents":[\#(carousel("Listen again", [mixTile]))]}}}"#)
        guard case .cards(let titled)? = HomeFeed.nextPage(unlinked).sections.first else {
            Issue.record("expected a card shelf")
            return
        }
        #expect(titled.layout == .speedDial, "known by its title when it leads nowhere, as the feed usually sends it")
    }

    @Test func knowsAnUntranslatedSpeedDialByItsAvatarOutsideEnglish() throws {
        let avatar = #"{"musicCarouselShelfRenderer":{"header":{"musicCarouselShelfBasicHeaderRenderer":{"title":{"runs":[{"text":"Unknown"}]},"thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[{"url":"https://lh3.googleusercontent.com/a","width":60,"height":60}]}}}}},"contents":[\#(mixTile)]}}"#
        let page = try json(#"{"continuationContents":{"sectionListContinuation":{"contents":[\#(avatar)]}}}"#)
        guard case .cards(let dial)? = HomeFeed.nextPage(page, language: "ja").sections.first,
              case .cards(let english)? = HomeFeed.nextPage(page).sections.first
        else {
            Issue.record("expected a card shelf")
            return
        }
        #expect(dial.title == "Speed dial" && dial.layout == .speedDial)
        #expect(english.title == "Unknown" && english.layout == .carousel, "English keeps to titles")
    }

    private func shelf(_ title: String, _ ids: [String], layout: CardLayout = .carousel) -> Section {
        .cards(CardSection(title: title, cards: ids.map { Card(kind: .album, id: $0, title: $0) }, layout: layout))
    }

    private func dial(_ ids: [String]) -> Section {
        shelf(HomeFeed.speedDialTitle, ids, layout: .speedDial)
    }

    private func songs(_ title: String, _ ids: [String]) -> Section {
        .tracks(TrackSection(title: title, tracks: ids.map { Track(id: $0, title: $0) }, mode: .section))
    }

    private func ids(_ section: Section) -> [String] {
        switch section {
        case .cards(let s): s.cards.map(\.id)
        case .tracks(let s): s.tracks.map(\.id)
        }
    }

    @Test func arrangesOwnShelvesInOneOrder() {
        let arranged = HomeFeed.arranged([
            shelf("Today's biggest hits", ["h"]), songs("Song mixes", ["q"]), shelf("Recaps", ["r"]), dial(["a"]), dial(["b"]),
            shelf("Forgotten favorites", ["f"]), shelf("Browse moods & genres", ["g"], layout: .chips),
        ])
        #expect(arranged.map(\.title) == [HomeFeed.speedDialTitle, "Song mixes", "Forgotten favorites"])
        #expect(ids(arranged[0]) == ["a"], "the first of two with one title")
        guard case .tracks(let mixes) = arranged[1] else {
            Issue.record("expected Song mixes as a track list")
            return
        }
        #expect(mixes.mode == .radio, "a song mix plays with a radio after it")

        let older = HomeFeed.arranged([songs("Quick picks", ["q"]), shelf("Listen again", ["l"])])
        #expect(older.map(\.title) == [HomeFeed.speedDialTitle, "Song mixes"], "a feed saved before Speed dial and Song mixes has them under old names")
        guard case .cards(let dial) = older[0] else {
            Issue.record("expected Speed dial's tiles")
            return
        }
        #expect(dial.layout == .speedDial)

        let renamed = HomeFeed.arranged([shelf("Neu", ["n"]), shelf("Alt", ["o"])])
        #expect(renamed.map(\.title) == ["Neu", "Alt"], "kept whole when nothing matches")
    }

    @Test func releasesShelvesFromTheTopDown() {
        var held = [shelf("Forgotten favorites", ["f"]), shelf("Recaps", ["r"]), dial(["a"])]
        var shown = HomeFeed.release(&held, after: [], done: false)
        #expect(shown.map(\.title) == [HomeFeed.speedDialTitle], "Forgotten favorites waits for Song mixes")

        held += [shelf("Mixed for you", ["m"]), songs("Song mixes", ["q"]), dial(["b"])]
        shown += HomeFeed.release(&held, after: shown, done: false)
        #expect(
            shown.map(\.title) == [HomeFeed.speedDialTitle, "Song mixes", "Forgotten favorites"],
            "Mixed for you waits for Trending songs for you, which may yet come"
        )

        shown += HomeFeed.release(&held, after: shown, done: true)
        #expect(
            shown.map(\.title) == [HomeFeed.speedDialTitle, "Song mixes", "Forgotten favorites", "Mixed for you"],
            "the rest once the feed ends, without the others"
        )
        #expect(ids(shown[0]) == ["a"], "the first of two with one title")
        #expect(held.isEmpty)
    }

    @Test func knowsSongMixesByEitherName() {
        for name in ["Song mixes", "Quick picks"] {
            let arranged = HomeFeed.arranged([songs("Covers and remixes", ["c"]), songs(name, ["q"]), dial(["a"])])
            #expect(arranged.map(\.title) == [HomeFeed.speedDialTitle, "Song mixes"], "\(name) shows as Song mixes")
        }
    }

    @Test func takesAnUnknownSongListForARenamedSongMixes() {
        var held = [dial(["a"]), shelf("Forgotten favorites", ["f"]), shelf("Albums for you", ["al"])]
        var shown = HomeFeed.release(&held, after: [], done: false)
        #expect(shown.map(\.title) == [HomeFeed.speedDialTitle])
        held.append(songs("Songs for now", ["s"]))
        #expect(HomeFeed.release(&held, after: shown, done: false).isEmpty, "Song mixes may yet come")
        held.append(songs("Covers and remixes", ["c"]))
        shown += HomeFeed.release(&held, after: shown, done: true)
        #expect(
            shown.map(\.title) == [HomeFeed.speedDialTitle, "Songs for now", "Forgotten favorites"],
            "the first unknown song list, once the feed ends"
        )
    }

    @Test func describesEveryShelfForTheSkeleton() {
        let shelves = YTMusic.homeShelves
        #expect(shelves.map(\.title) == HomeFeed.shelfOrder)
        #expect(shelves.map(\.layout) == [.speedDial, nil, .carousel, nil, .carousel, .carousel])
    }

    @Test func isCompleteOnceEveryShelfHasArrived() {
        let all = HomeFeed.shelfOrder.map { $0 == HomeFeed.speedDialTitle ? dial(["a"]) : shelf($0, ["x"]) }
        #expect(HomeFeed.isComplete(all))
        #expect(!HomeFeed.isComplete(Array(all.dropLast())), "a shelf may yet come")
        #expect(!HomeFeed.isComplete(Array(all.dropFirst())), "Speed dial may yet come")
    }

    /// A first page's token in YouTube's layout.
    private func feedToken(shelf: UInt8) -> String {
        func varint(_ value: Int) -> [UInt8] {
            var value = value
            var bytes: [UInt8] = []
            while value >= 0x80 {
                bytes.append(UInt8(value & 0x7f) | 0x80)
                value >>= 7
            }
            return bytes + [UInt8(value)]
        }
        func field(_ number: Int, _ value: [UInt8]) -> [UInt8] { varint(number << 3 | 2) + varint(value.count) + value }
        // Fields to step over: varint, fixed32, fixed64.
        var nested: [UInt8] = [0x18, 0xac, 0x02, 0x25, 1, 2, 3, 4, 0x29, 1, 2, 3, 4, 5, 6, 7, 8]
        nested += field(11, Array("snapshot_a-c".utf8))
        nested += field(318_126_543, [0x08, shelf + 1])
        // URL-safe and unpadded, as YouTube spells this layer.
        let nestedText = Data(nested).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let inner = [0x08, shelf] + field(15, Array(nestedText.utf8))
        let browse = field(2, Array("FEmusic_home".utf8)) + field(3, Array(Data(inner).base64EncodedString().utf8))
        return Data(field(80_226_972, browse)).base64EncodedString().replacingOccurrences(of: "=", with: "%3D")
    }

    @Test func makesTheLaterPagesTokens() {
        let token = feedToken(shelf: 3)
        #expect(token.hasSuffix("%3D"), "padded, as YouTube's are")
        #expect(HomeFeed.laterTokens(token) == [3, 6, 9, 12].map { feedToken(shelf: $0) })
        #expect(HomeFeed.laterTokens("not a token") == nil)
        // Short of the padding, which is optional.
        for length in 0..<token.count - "%3D".count {
            #expect(HomeFeed.laterTokens(String(token.prefix(length))) == nil, "cut at \(length)")
        }
        #expect(HomeFeed.laterTokens(feedToken(shelf: 0)) == nil, "no page length")
        #expect(HomeFeed.laterTokens(feedToken(shelf: 40)) == nil, "past one byte")
    }

    @Test func addsABatchUpToWhereItGoesWrong() throws {
        typealias Answer = Result<HomeFeed.Shelves, any Error>
        func page(_ title: String, _ next: String?) -> Answer { .success(([shelf(title, [title])], next)) }
        let refused = Answer.failure(YTMError(.http, "Invalid argument", status: 400))
        func read(_ answers: [Answer]) throws -> String {
            let batch = try HomeFeed.batch(["t1", "t2", "t3", "t4"], answers)
            return "\(batch.sections.map(\.title).joined(separator: " ")), next \(batch.next ?? "none"), \(batch.pages) pages"
        }

        let all = [page("a", "t2"), page("b", "t3"), page("c", "t4"), page("d", "t5")]
        #expect(try read(all) == "a b c d, next t5, 4 pages", "read on from the last")
        let ended = [page("a", "t2"), page("b", nil), page("", nil), page("", nil)]
        #expect(try read(ended) == "a b, next none, 2 pages", "the feed ended")
        let failed = [page("a", "t2"), page("b", "t3"), refused, page("d", nil)]
        #expect(try read(failed) == "a b, next t3, 2 pages", "the failed page read again")
        let elsewhere = [page("a", "other"), page("wrong", "t3"), page("wrong", "t4"), page("wrong", nil)]
        #expect(try read(elsewhere) == "a, next other, 1 pages", "made tokens that lead elsewhere are dropped")
        #expect(throws: YTMError.self) { try read([refused, page("b", "t3"), page("c", "t4"), page("d", nil)]) }

        let tokens = ["t1", "t2", "t3", "t4"]
        #expect(!HomeFeed.isCutShort(tokens, [nil, refused, nil, nil]), "the first may yet lead on")
        #expect(!HomeFeed.isCutShort(tokens, [page("a", "t2"), nil, page("c", "t4"), nil]))
        #expect(HomeFeed.isCutShort(tokens, [page("a", "t2"), refused, nil, nil]), "the pages after a failed one are wasted")
        #expect(HomeFeed.isCutShort(tokens, [page("a", nil), nil, nil, nil]), "the feed ended")
        #expect(!HomeFeed.isCutShort(tokens, [page("a", "t2"), page("b", "t3"), page("c", "t4"), page("d", nil)]), "the last may end")
    }

    @Test func keepsARenamedFeedWholeOnceItEnds() {
        var held = [shelf("Neu", ["n"]), shelf("Alt", ["o"])]
        #expect(HomeFeed.release(&held, after: [], done: false).isEmpty, "nothing yet: Speed dial may come")
        #expect(HomeFeed.release(&held, after: [], done: true).map(\.title) == ["Neu", "Alt"])
    }

    @Test func speedDialMixesInRecentPlays() throws {
        let recent = [
            Track(id: "c", title: "c", thumbnail: "https://lh3.googleusercontent.com/c=w120-h120-l90-rj"),
            Track(id: "d", title: "d"),
        ]
        let played = ["c", "x", "y", "z"].map { Track(id: $0, title: $0) }
        let sections = HomeFeed.addingRecent([dial(["a", "b", "c", "d", "e", "f", "g"]), shelf("Mixed for you", ["m"])], recent: played)
        #expect(
            ids(sections[0]) == ["a", "b", "c", "x", "d", "e", "f"],
            "YouTube's lead, one recent play after every three, c left where it was, length kept"
        )
        #expect(ids(sections[1]) == ["m"])

        let five = ["r1", "r2", "r3", "r4", "r5"].map { Track(id: $0, title: $0) }
        let shown = ids(HomeFeed.addingRecent([dial((0..<19).map { String($0) })], recent: five)[0])
        #expect(shown.count == 19)
        #expect(shown.indices.filter { shown[$0].hasPrefix("r") } == [3, 7, 11, 15], "as many as fit, never first")
        let six = (1...6).map { Track(id: "r\($0)", title: "") }
        let long = ids(HomeFeed.addingRecent([dial((0..<24).map { String($0) })], recent: six)[0])
        #expect(long.indices.filter { long[$0].hasPrefix("r") } == [3, 7, 11, 15, 19], "at most five")

        let made = HomeFeed.addingRecent([shelf("Quick picks", ["q"])], recent: recent)
        #expect(made.map(\.title) == [HomeFeed.speedDialTitle, "Quick picks"], "made when the feed has none")
        #expect(ids(made[0]) == ["c", "d"])
        guard case .cards(let tiles) = made[0] else {
            Issue.record("expected Speed dial's tiles")
            return
        }
        #expect(tiles.cards[0].kind == .song && tiles.cards[0].track?.id == "c")
        #expect(tiles.cards[0].thumbnail == Thumbnail.resized("https://lh3.googleusercontent.com/c=w120-h120-l90-rj", edge: Thumbnail.card))

        let none = HomeFeed.addingRecent([dial(["a"])], recent: [])
        #expect(ids(none[0]) == ["a"], "unchanged with nothing played")

        let many = (0..<15).map { Track(id: "p\($0)", title: "") }
        #expect(ids(HomeFeed.addingRecent([dial(["a"])], recent: many)[0]) == ["a"], "no slot within one pick")
        #expect(ids(HomeFeed.addingRecent([], recent: many)[0]).count == HomeFeed.recentShelf)
    }

    @Test func dropsAListRepeatingAnEarlierOne() {
        let copied = HomeFeed.withoutRepeats([
            dial(["a"]), songs("Song mixes", ["a", "q", "r"]), songs("Trending songs for you", ["q", "r"]), shelf("Mixed for you", ["q"]),
        ])
        #expect(copied.map(\.title) == [HomeFeed.speedDialTitle, "Song mixes", "Mixed for you"], "a copy goes; cards are never compared")
        #expect(ids(copied[1]) == ["a", "q", "r"])

        let shared = HomeFeed.withoutRepeats([songs("Song mixes", ["q", "r"]), songs("Trending songs for you", ["r", "t"])])
        #expect(ids(shared[1]) == ["t"], "only the songs already shown go")
    }

    @Test func readsAndArrangesLocalisedJapaneseHomeFeed() throws {
        let radioRow = #"{"musicResponsiveListItemRenderer":{"flexColumns":[\#(column(#"{"text":"夜に駆ける","navigationEndpoint":{"watchEndpoint":{"videoId":"r1","playlistId":"RDAMVMr1","params":"wAEB"}}}"#))]}}"#
        let page = try json(#"""
        {"contents":{"singleColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[
          \#(carousel("新しい発見とお気に入り", [mixTile])),
          \#(carousel("おすすめのミックス", [mixTile])),
          \#(carousel("おすすめの話題の曲", [row(1)])),
          \#(carousel("懐かしのお気に入り", [mixTile])),
          \#(carousel("曲からスタート", [radioRow])),
          \#(carousel("もう一度聴く", [mixTile]))]}}}}]}}}
        """#)
        let sections = try HomeFeed.firstPage(page, language: "ja").sections
        #expect(sections.map(\.title) == [
            "Fresh finds, old favorites",
            "Mixed for you",
            "Trending songs for you",
            "Forgotten favorites",
            "Song mixes",
            "Speed dial",
        ])
        #expect(HomeFeed.isComplete(sections))
        let arranged = HomeFeed.arranged(sections)
        #expect(arranged.map(\.title) == HomeFeed.shelfOrder)
        guard case .cards(let dial) = arranged[0], case .tracks(let mixes) = arranged[1] else {
            Issue.record("expected Speed dial then Song mixes")
            return
        }
        #expect(dial.layout == .speedDial)
        #expect(mixes.mode == .radio)
    }
}
