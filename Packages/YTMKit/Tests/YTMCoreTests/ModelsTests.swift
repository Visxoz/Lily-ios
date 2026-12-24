import Foundation
import Testing
@testable import YTMCore

@Test func joinsArtists() {
    #expect(ArtistRef.joined([.init(id: nil, name: "A"), .init(id: nil, name: "B"), .init(id: nil, name: "C")]) == "A, B, C")
}

@Test func listedArtistsAreLeftOutByNameWhateverItsCase() {
    let blocked = Blocked(listed: ListedArtists(["Aria Vale", "kelvin", "Aria vale"]))
    let listed = Track(id: "a", title: "", artists: [ArtistRef(id: "UC1", name: "ARIA VALE")])
    let other = Track(id: "b", title: "", artists: [ArtistRef(id: nil, name: "Pond")])
    #expect(blocked.has(listed) && !blocked.has(other))
    #expect(blocked.has(Track(id: "k", title: "", artists: [ArtistRef(id: nil, name: "\u{212A}ELVIN")])), "a capital folding to ASCII")
    #expect(blocked.listed?.count == 2, "each name once")
    #expect(ListedArtists(["SLØWBREAKER"]).has("sløwbreaker"), "a capital beyond ASCII")
    let (kept, index) = [listed, other, listed].removingSongs(by: blocked, sparing: 2)
    #expect(kept.map(\.id) == ["b", "a"] && index == 1, "bar the one chosen")
    #expect([listed, other].leavingOut(blocked).map(\.id) == ["b"])
    #expect(Blocked().isEmpty && !Blocked().has(listed))
}

@Test func indexedBlockedAndSparedArtistsMatchTheSameNamesAsIndividualChecks() {
    let artists = [
        ArtistRef(id: "UC1", name: "Beyoncé"),
        ArtistRef(id: nil, name: "Земфира"),
        ArtistRef(id: nil, name: "東京"),
        ArtistRef(id: "UC2", name: "Kelvin"),
        ArtistRef(id: nil, name: "Straße"),
        ArtistRef(id: nil, name: "ſound"),
        ArtistRef(id: nil, name: "𐐀"),
        ArtistRef(id: nil, name: "ᾳ\u{327}"),
        ArtistRef(id: nil, name: "Weiss"),
    ]
    let index = ArtistIndex(artists)
    let blocked = Blocked(artists: artists)
    let tagged = Blocked(spared: artists, tagged: ["t"])
    let names = ["BEYONCE\u{301}", "Beyonce", "ЗЕМФИРА", "東京", "東京駅", "KELVIN", "STRASSE", "Sound", "𐐨", "Α\u{327}\u{345}", "Weiß", "Pond"]
    let listed = Blocked(listed: ListedArtists(names.map { $0[...] }), spared: artists)
    for name in names {
        let track = Track(id: "t", title: "", artists: [ArtistRef(id: "UC3", name: name)])
        let matches = track.isBy(anyOf: artists)
        #expect(blocked.has(track) == matches)
        #expect(tagged.has(track) == !matches)
        #expect(listed.has(track) == !matches)
        #expect(track.artists.contains(where: index.contains) == matches)
    }
    #expect(index.contains(ArtistRef(id: "UC3", name: "Weiß")), "a spelling folding to a listed ASCII one")
    #expect(!ArtistIndex().contains(artists[0]))
    let alias = Track(id: "t", title: "", artists: [ArtistRef(id: nil, name: "Pond"), ArtistRef(id: "UC1", name: "Alias")])
    #expect(blocked.has(alias) && !tagged.has(alias))
    let other = Track(id: "o", title: "", artists: [ArtistRef(id: nil, name: "Beyonce")])
    let picked = Track(id: "p", title: "", artists: [ArtistRef(id: nil, name: "BEYONCÉ")])
    let kept = [alias, other, picked, picked].removingSongs(by: blocked, sparing: 2)
    #expect(kept.tracks.map(\.id) == ["o", "p"] && kept.index == 1)
}

@Test func explicitSongsAreSkippedOrHidden() {
    let explicit = Track(id: "e", title: "", isExplicit: true)
    let clean = Track(id: "c", title: "")
    #expect(Blocked(explicit: true).has(explicit) && !Blocked(explicit: true).has(clean) && !Blocked().has(explicit))
    let page = Page(header: PageHeader(title: "Album"), sections: [
        .tracks(TrackSection(title: "", tracks: [explicit], mode: .section)),
        .tracks(TrackSection(title: "More", tracks: [explicit, clean], mode: .section)),
        .cards(CardSection(title: "Tiles", cards: [Card(song: explicit)], layout: .carousel)),
    ])
    let hidden = page.leavingOutExplicit().sections
    #expect(hidden.count == 2 && hidden[0] == .tracks(TrackSection(title: "", tracks: [], mode: .section)), "the header list stays")
    #expect(hidden[1] == .tracks(TrackSection(title: "More", tracks: [clean], mode: .section)), "an emptied shelf goes")
    let none = Page(sections: [.tracks(TrackSection(title: "", tracks: [clean], mode: .section))])
    #expect(none.leavingOutExplicit() == none)
}

@Test func leavesDislikedSongsOutWithThisSessionsRatingFirst() {
    var listed = Track(id: "listed", title: "")
    listed.rating = .dislike
    let rated = Track(id: "rated", title: "")
    let clean = Track(id: "clean", title: "")
    var ratings: [String: Rating] = ["rated": .dislike]
    #expect([listed, rated, clean].leavingOut(Blocked(disliked: ratings)).map(\.id) == ["clean"])
    // Taken back this session, or the setting off, lets it through
    ratings["listed"] = Rating.none
    #expect(!Blocked(disliked: ratings).has(listed))
    #expect(!Blocked().has(listed) && !Blocked(disliked: [:]).isEmpty, "on with nothing rated still reads rows")
}

@Test func leavesSongsYouTubeLabelsAIOutUnlessTheirArtistIsSpared() {
    let artist = ArtistRef(id: "UC1", name: "Aria Vale")
    let tagged = Track(id: "t", title: "", artists: [artist])
    let blocked = Blocked(tagged: ["t"])
    #expect(!blocked.isEmpty && blocked.has(tagged) && !blocked.has(Track(id: "c", title: "", artists: [artist])))
    #expect(!Blocked(spared: [artist], tagged: ["t"]).has(tagged))
}

@Test func badgesPremiumFormatsAtTheirNominalBitrate() throws {
    let url = try #require(URL(string: "https://r1.googlevideo.com/x"))
    func badge(_ itag: Int, _ codec: AudioCodec, _ bitrate: Int) -> String {
        ResolvedStream(
            url: url, headers: [:], itag: itag, codec: codec, contentLength: 1, bitrate: bitrate,
            duration: nil, loudnessDb: nil
        ).badge
    }
    #expect(badge(774, .opus, 284_000) == "OPUS 256")
    #expect(badge(141, .aac, 262_000) == "AAC 256")
    #expect(badge(251, .opus, 135_400) == "OPUS 135")
}

@Test func aKeptStreamServesOnlyAsGoodAChoiceAsItWasAsked() throws {
    let free = StreamAsk(quality: .high, premiumPath: false)
    #expect(free.serves(.high, premiumPath: false) && free.serves(.normal, premiumPath: false), "a better copy")
    #expect(!free.serves(.high, premiumPath: true), "the Premium path now wanted")
    #expect(StreamAsk(quality: .normal, premiumPath: true).serves(.low, premiumPath: true))
    #expect(!StreamAsk(quality: .normal, premiumPath: true).serves(.high, premiumPath: false), "worse than asked")
    let old = Data(#"{"url":"https://rr1.googlevideo.com/videoplayback","headers":{},"itag":251,"codec":"opus","contentLength":1,"bitrate":1,"isPremium":false}"#.utf8)
    #expect(try JSONDecoder().decode(ResolvedStream.self, from: old).asked == nil, "a copy kept before what was asked was recorded")
}

@Test func linksNameEachKindAndSkipPagesWithoutOne() {
    #expect(Track(id: "dQw4w9WgXcQ", title: "").link == "https://music.youtube.com/watch?v=dQw4w9WgXcQ")
    #expect(Card(kind: .song, id: "v", title: "").link == "https://music.youtube.com/watch?v=v")
    #expect(Route.album("MPREb_x").link == "https://music.youtube.com/browse/MPREb_x")
    #expect(Route.playlist("PLx").link == "https://music.youtube.com/playlist?list=PLx")
    #expect(Route.artist("UCx").link == "https://music.youtube.com/channel/UCx")
    #expect(Card(kind: .artist, id: "UCx", title: "").link == Route.artist("UCx").link)
    #expect(Card(kind: .genre, id: "x", title: "").link == nil)
    #expect(Route.home.link == nil)
    #expect(Route.search("x").link == nil)
}

@Test func decodesASearchRouteSavedBeforeSearchKinds() throws {
    let saved = Data(#"{"search":{"_0":"x"}}"#.utf8)
    #expect(try JSONDecoder().decode(Route.self, from: saved) == .search("x"))
}

@Test func decodesATrackSavedBeforeEpisodesAndUploads() throws {
    let saved = Data(#"{"id":"s","title":"Song","artists":[],"isVideo":false}"#.utf8)
    let old = try JSONDecoder().decode(Track.self, from: saved)
    #expect(!old.isEpisode && !old.isUpload)
}

@Test func decodesAPageHeaderSavedBeforeItReadOwnershipAndLibraryState() throws {
    let saved = Data(#"{"label":"Playlist","title":"Road trip","subtitle":"","meta":"12 songs","banner":false}"#.utf8)
    let header = try JSONDecoder().decode(PageHeader.self, from: saved)
    #expect(header.title == "Road trip" && header.editable == nil && header.saved == nil && header.count == nil)
}
