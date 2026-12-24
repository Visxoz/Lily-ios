import Foundation
import Synchronization
import Testing
@testable import YTMCore

/// Deezer's and Tidal's answers of 30 November 2026, trimmed to the fields read and a few beside them
@Suite struct TidalCoversTests {
    private let formation = #"""
        {"data":[
        {"id":669486732,"title":"Formation","isrc":"USSM11603186","duration":206,"artist":{"id":145,"name":"Beyoncé"},"album":{"id":94528282,"title":"Lemonade"},"type":"track"},
        {"id":669486602,"title":"Formation","isrc":"USSM11603193","duration":206,"artist":{"id":145,"name":"Beyoncé"},"album":{"id":94528272,"title":"Lemonade"},"type":"track"},
        {"id":667004242,"title":"Formation (Homecoming Live)","isrc":"USSM11902734","duration":262,"artist":{"id":145,"name":"Beyoncé"},"album":{"id":93981892,"title":"HOMECOMING: THE LIVE ALBUM"},"type":"track"},
        {"id":2454347025,"title":"Formation (made popular by Beyoncé) [backing version]","isrc":"USSYS1084236","duration":275,"artist":{"id":227609585,"name":"Party Tyme"},"album":{"id":487963715,"title":"R&B Female Hits 8 - Party Tyme (Backing Versions)"},"type":"track"}
        ],"total":39}
        """#

    private let saoko = #"""
        {"data":[
        {"id":1685337377,"title":"SAOKO","isrc":"USSM12109218","duration":137,"artist":{"id":554792,"name":"ROSALÍA"},"album":{"id":302867697,"title":"MOTOMAMI"},"type":"track"},
        {"id":1902533987,"title":"SAOKO","isrc":"USSM12109218","duration":137,"artist":{"id":554792,"name":"ROSALÍA"},"album":{"id":354063347,"title":"MOTOMAMI +"},"type":"track"},
        {"id":2010117817,"title":"Saoko","isrc":"ARA822200491","duration":136,"artist":{"id":154357,"name":"Sweet Little Band"},"album":{"id":374425487,"title":"Babies Go Rosalía"},"type":"track"}
        ],"total":6}
        """#

    private let formationEditions = #"""
        {"limit":10,"offset":0,"totalNumberOfItems":2,"items":[
        {"id":108043434,"title":"Formation","isrc":"USSM11603186","artists":[{"id":1566,"name":"Beyoncé","type":"MAIN"}],"album":{"id":108043414,"title":"Lemonade","cover":"e85770cd-4d4a-4651-815b-a1ce6cc6aaa8","vibrantColor":"#FFFFFF","videoCover":"07942bd5-bddc-4301-95bf-dc4cd2c593fa"}},
        {"id":59727868,"title":"FORMATION","isrc":"USSM11603186","artists":[{"id":1566,"name":"Beyoncé","type":"MAIN"}],"album":{"id":59727856,"title":"LEMONADE","cover":"2b3c28fe-bfb8-48b1-9ad7-f912847f3d71","vibrantColor":"#FFFFFF","videoCover":"0f00d544-9d83-4455-b728-fbecd82b1917"}}
        ]}
        """#

    private let boxerEditions = #"""
        {"limit":10,"offset":0,"totalNumberOfItems":6,"items":[
        {"id":12748794,"title":"The Boxer","isrc":"USSM16900831","artists":[{"id":116,"name":"Simon & Garfunkel","type":"MAIN"}],"album":{"id":650230,"title":"Bridge Over Troubled Water","cover":"31f16f05-4c0e-4637-9232-6d9b07972f44","videoCover":"83d3cdf1-2d24-4a65-94b3-9979cb17695e"}},
        {"id":109335460,"title":"The Boxer","isrc":"USSM16900831","artists":[{"id":116,"name":"Simon & Garfunkel","type":"MAIN"}],"album":{"id":109335457,"title":"Greatest Hits","cover":"234afe5e-3c1a-4813-9fcc-3609f36c09be","videoCover":null}}
        ]}
        """#

    private let saokoEditions = #"""
        {"limit":10,"offset":0,"totalNumberOfItems":2,"items":[
        {"id":220809480,"title":"SAOKO","isrc":"USSM12109218","artists":[{"id":4748331,"name":"ROSALÍA","type":"MAIN"}],"album":{"id":220809479,"title":"MOTOMAMI","cover":"5a4f508b-f83a-4d0b-a8f7-718bd6fefd9b","videoCover":null}},
        {"id":246965718,"title":"SAOKO","isrc":"USSM12109218","artists":[{"id":4748331,"name":"ROSALÍA","type":"MAIN"}],"album":{"id":246965715,"title":"MOTOMAMI +","cover":"c840576e-c7da-4d47-a641-e1d9ada3b26d","videoCover":"95e0925e-570c-4b83-9568-453fc562e3ab"}}
        ]}
        """#

    private func isrc(_ answer: String, title: String, artist: String, album: String, duration: Int? = nil) throws -> String? {
        try TidalCovers.isrcs(in: json(answer)["data"].array, title: title, artist: artist, album: album, duration: duration).first
    }

    private func video(_ answer: String, album: String) throws -> String? {
        try TidalCovers.cover(in: json(answer)["items"].array, album: album).cover?.video.absoluteString
    }

    private func named(_ answer: String, album: String) throws -> Bool {
        try TidalCovers.cover(in: json(answer)["items"].array, album: album).named
    }

    @Test func findsTheSongsISRC() throws {
        #expect(try isrc(formation, title: "Formation", artist: "Beyoncé", album: "Lemonade") == "USSM11603186")
        #expect(try isrc(formation, title: "Formation", artist: "Beyonce", album: "Lemonade") == "USSM11603186", "accents folded")
        #expect(try isrc(formation, title: "Formation", artist: "Beyoncé", album: "Homecoming") == "USSM11603186", "off its album, the first sure one")
        #expect(try isrc(saoko, title: "SAOKO", artist: "Rosalía", album: "MOTOMAMI") == "USSM12109218")
    }

    @Test func takesOneOnTheAlbumFirstTrimmed() throws {
        let editions = #"{"data":[{"title":"A","isrc":"X1","artist":{"name":"B"},"album":{"title":"A - Single"}},{"title":"A","isrc":" Y2 ","artist":{"name":"B"},"album":{"title":"LP"}}]}"#
        #expect(try isrc(editions, title: "A", artist: "B", album: "LP") == "Y2")
        #expect(try isrc(editions, title: "A", artist: "B", album: "Live") == "X1")
        #expect(try isrc(#"{"data":[{"title":"A","isrc":" ","artist":{"name":"B"}}]}"#, title: "A", artist: "B", album: "LP") == nil)
    }

    @Test func keepsAnotherEditionsISRCForASecondAsk() throws {
        let both = try TidalCovers.isrcs(in: json(formation)["data"].array, title: "Formation", artist: "Beyoncé", album: "Lemonade", duration: nil)
        #expect(both == ["USSM11603186", "USSM11603193"], "clean and explicit")
        let once = try TidalCovers.isrcs(in: json(saoko)["data"].array, title: "SAOKO", artist: "Rosalía", album: "MOTOMAMI", duration: nil)
        #expect(once == ["USSM12109218"], "one recording on two albums")
        let three = #"{"data":[{"title":"A","isrc":"X1","artist":{"name":"B"}},{"title":"A","isrc":"X2","artist":{"name":"B"}},{"title":"A","isrc":"X3","artist":{"name":"B"}}]}"#
        #expect(try TidalCovers.isrcs(in: json(three)["data"].array, title: "A", artist: "B", album: "LP", duration: nil) == ["X1", "X2"], "one more ask at most")
    }

    @Test func needsTheExactTitleAndArtist() throws {
        #expect(try isrc(formation, title: "Formation", artist: "ABBA", album: "Lemonade") == nil)
        #expect(try isrc(formation, title: "Formations", artist: "Beyoncé", album: "Lemonade") == nil)
        #expect(try isrc(saoko, title: "SAOKO", artist: "Rosal", album: "MOTOMAMI") == nil, "never part of a name")
        #expect(try isrc(formation, title: "÷", artist: "Beyoncé", album: "Lemonade") == nil, "only symbols")
    }

    @Test func checksTheLengthWhereKnown() throws {
        #expect(try isrc(formation, title: "Formation", artist: "Beyoncé", album: "Lemonade", duration: 209) == "USSM11603186", "within 3 s")
        #expect(try isrc(formation, title: "Formation", artist: "Beyoncé", album: "Lemonade", duration: 220) == nil, "another cut")
        let untimed = #"{"data":[{"title":"A","isrc":"X1","artist":{"name":"B"}}]}"#
        #expect(try isrc(untimed, title: "A", artist: "B", album: "LP", duration: 200) == nil, "a length that can't be checked")
        #expect(try isrc(untimed, title: "A", artist: "B", album: "LP") == "X1", "none to check")
    }

    @Test func asksForBoundedEditionsAndDeezerResults() throws {
        let url = try #require(TidalCovers.editions(of: "USSM11603186"))
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(url.host() == "api.tidal.com" && url.path() == "/v1/tracks")
        #expect(query.contains(URLQueryItem(name: "isrc", value: "USSM11603186")), "the song")
        #expect(query.contains(URLQueryItem(name: "limit", value: "25")))
        let deezer = try #require(TidalCovers.search(title: "Formation", artist: "Beyoncé"))
        let deezerQuery = try #require(URLComponents(url: deezer, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(deezer.host() == "api.deezer.com" && deezer.path() == "/search/track")
        #expect(deezerQuery.contains(URLQueryItem(name: "limit", value: "5")))
    }

    @Test func takesTheAlbumsMovingCover() throws {
        #expect(try video(formationEditions, album: "Lemonade") == "https://resources.tidal.com/videos/07942bd5/bddc/4301/95bf/dc4cd2c593fa/640x640.mp4")
        #expect(try video(boxerEditions, album: "Bridge Over Troubled Water") == "https://resources.tidal.com/videos/83d3cdf1/2d24/4a65/94b3/9979cb17695e/640x640.mp4")
        // The deluxe edition is named alike once normalised, as Apple's matches are
        #expect(try video(saokoEditions, album: "MOTOMAMI") == "https://resources.tidal.com/videos/95e0925e/570c/4b83/9568/453fc562e3ab/640x640.mp4", "an edition without one passed over")
    }

    @Test func givesNoneForAnotherAlbumOrOneWithout() throws {
        #expect(try video(formationEditions, album: "Homecoming") == nil)
        #expect(try video(boxerEditions, album: "Greatest Hits") == nil)
        #expect(try video(boxerEditions, album: "+") == nil, "only symbols")
        #expect(try named(boxerEditions, album: "Greatest Hits"), "none is the album's where Tidal has it")
        #expect(try !named(formationEditions, album: "Homecoming"), "none is the song's where Tidal hasn't the album")
        let blankAlbum = #"{"items":[{"album":{"title":"","videoCover":"07942bd5-bddc-4301-95bf-dc4cd2c593fa"}}]}"#
        #expect(try video(blankAlbum, album: "") == nil && !named(blankAlbum, album: ""), "empty album never matches")
    }

    @Test func matchesANameOfOnlySymbolsByItself() throws {
        let editions = #"""
            {"items":[
            {"album":{"title":"★","videoCover":"83d3cdf1-2d24-4a65-94b3-9979cb17695e"}},
            {"album":{"title":"÷ (Deluxe)","videoCover":"83d3cdf1-2d24-4a65-94b3-9979cb17695f"}},
            {"album":{"title":" ÷ ","videoCover":"07942bd5-bddc-4301-95bf-dc4cd2c593fa"}}
            ]}
            """#
        #expect(try video(editions, album: "÷") == "https://resources.tidal.com/videos/07942bd5/bddc/4301/95bf/dc4cd2c593fa/640x640.mp4")
        #expect(try !named(editions, album: "+"), "another album of only symbols isn't this one")
    }

    @Test func makesCompactClipFromTheCoverID() throws {
        let cover = try #require(TidalCovers.clip("07942bd5-bddc-4301-95bf-dc4cd2c593fa"))
        #expect(cover.video.absoluteString == "https://resources.tidal.com/videos/07942bd5/bddc/4301/95bf/dc4cd2c593fa/640x640.mp4")
        #expect(cover.still == nil)
        let malformed = [
            "", "07942bd5-bddc-4301-95bf", "07942bd5-bddc-4301-95bf-dc4cd2c593fa-00", "07942bd5-bddc--95bf-dc4cd2c593fa",
            "../..-a-b-c-d", "g7942bd5-bddc-4301-95bf-dc4cd2c593fa",
        ]
        for id in malformed {
            #expect(TidalCovers.clip(id) == nil, "\(id)")
        }
    }

    @Test(arguments: [(429, true), (503, true), (403, false)])
    func aSecondEditionsFailureSticksOnlyWhenLasting(status: Int, askedAgain: Bool) async {
        let answer = await TidalCovers().covers(
            title: "Formation", artist: "Beyoncé", album: "Lemonade", duration: 206, cellular: false,
            fetch: { request in
                if request.url?.host() == "api.deezer.com" { return Data(self.formation.utf8) }
                guard request.url?.query()?.contains("USSM11603186") == true else { throw YTMError(status: status) }
                return Data(#"{"items":[{"album":{"title":"Lemonade","videoCover":null}}]}"#.utf8)
            }
        )
        #expect((answer == nil) == askedAgain)
        #expect(askedAgain || answer?.covers.isEmpty == true && answer?.forAlbum == true, "a refusal is the album's miss")
    }

    @Test func coolsDownForSixtySecondsAfterDeezerQuotaError() async throws {
        let quotaReply = Data(#"{"error":{"type":"Exception","message":"Quota limit exceeded","code":4}}"#.utf8)
        let otherError = Data(#"{"error":{"type":"Exception","message":"Other","code":500}}"#.utf8)
        #expect(TidalCovers.isDeezerQuotaError(try JSON(data: quotaReply)))
        #expect(!TidalCovers.isDeezerQuotaError(try JSON(data: otherError)))
        #expect(!TidalCovers.isDeezerQuotaError(try JSON(data: Data(formation.utf8))))

        final class Requests: Sendable {
            let count = Mutex(0)
            func bump() { count.withLock { $0 += 1 } }
            var value: Int { count.withLock(\.self) }
        }

        let tidal = TidalCovers()
        let requests = Requests()
        let start = ContinuousClock.now

        // First call hits Deezer quota error (code 4) and opens a 60s cooldown
        let first = await tidal.covers(
            title: "Formation", artist: "Beyoncé", album: "Lemonade", duration: 206, cellular: false, now: { start }
        ) { _ in
            requests.bump()
            return quotaReply
        }
        #expect(first == nil && requests.value == 1)

        // Second call within 60s skips Deezer with zero requests
        let skipped = await tidal.covers(
            title: "SAOKO", artist: "ROSALÍA", album: "MOTOMAMI", duration: 137, cellular: false, now: { start + .seconds(30) }
        ) { _ in
            requests.bump()
            return Data(self.formation.utf8)
        }
        #expect(skipped == nil && requests.value == 1, "cooldown skips Deezer while quota is exhausted")

        // After 60s, calls resume querying Deezer
        let resumed = await tidal.covers(
            title: "Unknown", artist: "Artist", album: "Album", duration: 200, cellular: false,
            now: { start + TidalCovers.quotaCooldown }
        ) { _ in
            requests.bump()
            return Data(#"{"data":[]}"#.utf8)
        }
        #expect(resumed?.covers.isEmpty == true && requests.value == 2)

        // Concurrent quota errors never move deezerBlockedUntil backwards
        let monotonic = TidalCovers()
        let monotonicRequests = Requests()
        let (earlyStarted, markEarlyStarted) = AsyncStream<Void>.makeStream()
        let (releaseEarly, openEarly) = AsyncStream<Void>.makeStream()
        let earlyCall = Task {
            await monotonic.covers(
                title: "A", artist: "B", album: "C", duration: 200, cellular: false, now: { start }
            ) { _ in
                monotonicRequests.bump()
                markEarlyStarted.yield()
                for await _ in releaseEarly { break }
                return quotaReply
            }
        }
        for await _ in earlyStarted { break }
        // Later call sets cooldown to start + 20s + 60s
        _ = await monotonic.covers(
            title: "D", artist: "E", album: "F", duration: 200, cellular: false, now: { start + .seconds(20) }
        ) { _ in
            monotonicRequests.bump()
            return quotaReply
        }
        // Earlier call finishes late with an earlier clock instant and must not shorten the cooldown
        openEarly.finish()
        _ = await earlyCall.value
        let stillBlocked = await monotonic.covers(
            title: "G", artist: "H", album: "I", duration: 200, cellular: false, now: { start + .seconds(70) }
        ) { _ in
            monotonicRequests.bump()
            return Data(#"{"data":[]}"#.utf8)
        }
        #expect(stillBlocked == nil && monotonicRequests.value == 2, "later cooldown survives an older quota reply")
    }
}
