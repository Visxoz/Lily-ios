import Foundation
import Testing
@testable import YTMCore

@Suite struct ShazamTests {
    /// Cut down to what's read, laid out as Shazam answers
    private let known = Data(#"""
        {"matches":[{"id":"1","offset":31.4}],"track":{"title":"Get Lucky (feat. Pharrell Williams & Nile Rodgers)","subtitle":"Daft Punk",
        "images":{"background":"https://is1-ssl.mzstatic.com/b.jpg","coverart":"https://is1-ssl.mzstatic.com/a.jpg"},
        "sections":[{"type":"SONG","metadata":[{"title":"Album","text":"Random Access Memories"},{"title":"Released","text":"2013"}]},
        {"type":"RELATED"}]},"tagid":"A"}
        """#.utf8)

    @Test func readsTheSong() throws {
        let song = try #require(try Shazam.song(in: known))
        #expect(song.title == "Get Lucky (feat. Pharrell Williams & Nile Rodgers)")
        #expect(song.artist == "Daft Punk")
        #expect(song.album == "Random Access Memories")
        #expect(song.artwork == "https://is1-ssl.mzstatic.com/a.jpg")
    }

    @Test func tellsNoMatchFromABrokenAnswer() throws {
        #expect(try Shazam.song(in: Data(#"{"matches":[],"retryms":3000,"tagid":"A"}"#.utf8)) == nil)
        #expect(throws: YTMError.self) { try Shazam.song(in: Data("<html>".utf8)) }
    }

    @Test func sendsTheSignatureToShazamAlone() throws {
        let request = try Shazam.request(signature: Data([1, 2, 3]), milliseconds: 3_000)
        let url = try #require(request.url)
        #expect(url.host() == "amp.shazam.com" && HTTP.isAllowed(url))
        #expect(request.httpMethod == "POST")
        let body = try JSON(data: try #require(request.httpBody))
        #expect(body["signature", "uri"].string == "data:audio/vnd.shazam.sig;base64,AQID")
        #expect(body["signature", "samplems"].int == 3_000)
    }

    @Test func findsTheSameSongOnYouTubeMusic() throws {
        let song = try #require(try Shazam.song(in: known))
        #expect(song.query == "Get Lucky (feat. Pharrell Williams & Nile Rodgers) Daft Punk")
        func track(_ id: String, _ title: String, _ artist: String) -> Track {
            Track(id: id, title: title, artists: [ArtistRef(id: nil, name: artist)], duration: 369)
        }
        let found = [
            track("remix000001", "Get Lucky (Remix)", "Daft Punk"), track("cover000001", "Get Lucky", "Someone Else"),
            track("song0000001", "Get Lucky", "Daft Punk"),
        ]
        #expect(song.row.song(among: found)?.id == "song0000001")
        #expect(song.row.song(among: Array(found.prefix(2))) == nil)
    }
}
