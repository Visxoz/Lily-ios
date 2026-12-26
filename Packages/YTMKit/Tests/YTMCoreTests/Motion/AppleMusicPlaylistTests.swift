import Testing
@testable import YTMCore

private let id = "pl.f4d106fed2bd41149aaacabb233eb5eb"

@Suite struct AppleMusicPlaylistTests {
    // MARK: - Links

    @Test(arguments: [
        ("https://music.apple.com/gb/playlist/todays-hits/\(id)", "gb", id),
        ("https://music.apple.com/us/playlist/\(id)", "us", id),
        ("https://music.apple.com/jp/playlist/%E5%A4%8F/\(id)?l=en-GB", "jp", id),
        ("https://music.apple.com/de/playlist/road-trip/pl.u-AbCd12EfGh", "de", "pl.u-AbCd12EfGh"),
        ("  \n https://music.apple.com/gb/playlist/todays-hits/\(id)/\t ", "gb", id),
    ])
    func readsAPlaylistLink(_ link: String, storefront: String, id: String) throws {
        let playlist = try #require(AppleMusicPlaylist(link: link))
        #expect(playlist.storefront == storefront && playlist.id == id)
    }

    @Test(arguments: [
        "http://music.apple.com/gb/playlist/todays-hits/\(id)",
        "https://music.apple.com.example.com/gb/playlist/todays-hits/\(id)",
        "https://example.com/gb/playlist/todays-hits/\(id)",
        "https://music.apple.com/gb/album/todays-hits/\(id)",
        "https://music.apple.com/gb/playlist/todays-hits/1440857781",
        "https://music.apple.com/gb/playlist/todays-hits/pl.",
        "https://music.apple.com/gb/playlist/todays-hits/pl.a%2F..%2Fb",
        "https://music.apple.com/gb/playlist/todays-hits/\(id)/more",
        "https://music.apple.com/playlist/todays-hits/\(id)",
        "https://music.apple.com/GBR/playlist/todays-hits/\(id)",
        "https://music.apple.com/library/playlist/p.AbCd12EfGh",
        id,
        "",
    ])
    func passesOverAnythingButAPlaylistLink(_ link: String) {
        #expect(AppleMusicPlaylist(link: link) == nil)
    }

    // MARK: - Songs

    private func songs(next: String? = nil) throws -> JSON {
        let next = next.map { #""next":"\#($0)","# } ?? ""
        return try json(#"""
            {"href":"/v1/catalog/gb/playlists/\#(id)/tracks",\#(next)"data":[
            {"id":"1","type":"songs","attributes":{"name":"Get Lucky (feat. Pharrell Williams)","artistName":"Daft Punk",
              "albumName":"Random Access Memories","durationInMillis":369626}},
            {"id":"2","type":"music-videos","attributes":{"name":"Loose","artistName":"Band","durationInMillis":254000}},
            {"id":"3","type":"songs"}
            ]}
            """#)
    }

    @Test func readsTheLastPagePassingOverWhatHasNoName() throws {
        let page = try #require(AppleMusicCatalogue.page(of: songs(), from: 300, count: 900))
        #expect(page.items == [
            ImportRow(
                title: "Get Lucky (feat. Pharrell Williams)", artist: "Daft Punk", album: "Random Access Memories", duration: 369.626
            ),
            ImportRow(title: "Loose", artist: "Band"),
        ])
        #expect(page.read == 3 && page.total == 303, "no next page is the end, whatever Apple's count")
    }

    @Test func goesOnFromWhereAppleNamesTheNextPage() throws {
        let next = "/v1/catalog/gb/playlists/\(id)/tracks?offset=600"
        let counted = try #require(AppleMusicCatalogue.page(of: songs(next: next), from: 300, count: 900))
        #expect(counted.read == 300 && counted.total == 900, "songs Apple left out still count toward the next page")
        for count in [nil, 450] {
            let page = try #require(AppleMusicCatalogue.page(of: songs(next: next), from: 300, count: count))
            #expect(page.total == 601, "a missing or low count never ends the list early")
        }
    }

    @Test(arguments: ["/tracks", "/tracks?offset=x", "/tracks?offset=300", "/tracks?offset=601", "/tracks?offset=\(Int.max)"])
    func refusesANextPageThatIsNotTheNext(_ next: String) throws {
        #expect(try AppleMusicCatalogue.page(of: songs(next: next), from: 300, count: nil) == nil)
    }

    @Test func tellsAnEmptyPlaylistFromAnotherShape() throws {
        let empty = try #require(AppleMusicCatalogue.page(of: json(#"{"data":[]}"#), from: 0, count: 0))
        #expect(empty.items.isEmpty && empty.total == 0)
        #expect(try AppleMusicCatalogue.page(of: json(#"{"errors":[]}"#), from: 0, count: nil) == nil)
    }
}
