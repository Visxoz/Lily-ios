import Foundation
import Synchronization
import Testing
@testable import YTMCore

@Suite struct AppleMusicCatalogueTests {
    private func albums(_ items: String...) throws -> [JSON] {
        try JSON(data: Data("[\(items.joined(separator: ","))]".utf8)).array
    }

    private func album(_ name: String, by artist: String, video: String? = nil) -> String {
        let editorial = video.map {
            #","editorialVideo":{"motionDetailSquare":{"video":"https://mvod.itunes.apple.com/\#($0)/square.m3u8"},"motionDetailTall":{"video":"https://mvod.itunes.apple.com/\#($0)/tall.m3u8","previewFrame":{"url":"https://is1-ssl.mzstatic.com/image/thumb/\#($0)/Preview.png/{w}x{h}bb.jpg"}}}"#
        } ?? ""
        return #"{"id":"1","attributes":{"name":"\#(name)","artistName":"\#(artist)"\#(editorial)}}"#
    }

    private func tall(_ albums: [JSON], album: String, artist: String) -> String? {
        AppleMusicCatalogue.covers(in: albums, album: album, artist: artist)[.tall]?.video.absoluteString
    }

    @Test func takesTheExactAlbumWithAVideoAmongItsVersions() throws {
        let found = try albums(
            album("SOS Deluxe: LANA", by: "SZA", video: "deluxe"),
            album("SOS", by: "SZA"),
            album("SOS", by: "SZA", video: "explicit"),
            album("SOS", by: "SZA", video: "later")
        )
        let covers = AppleMusicCatalogue.covers(in: found, album: "SOS", artist: "SZA")
        #expect(covers[.tall]?.video.absoluteString == "https://mvod.itunes.apple.com/explicit/tall.m3u8")
        #expect(covers[.square]?.video.absoluteString == "https://mvod.itunes.apple.com/explicit/square.m3u8")
    }

    @Test func takesApplesStillAtTheSizeItIsDrawn() throws {
        let covers = try AppleMusicCatalogue.covers(in: albums(album("SOS", by: "SZA", video: "sos")), album: "SOS", artist: "SZA")
        #expect(covers[.tall]?.still?.absoluteString == "https://is1-ssl.mzstatic.com/image/thumb/sos/Preview.png/480x640bb.jpg")
        #expect(covers[.square]?.still == nil)
        #expect(MotionShape.square.still("https://is2-ssl.mzstatic.com/a.png/{w}x{h}{c}.{f}")?.absoluteString == "https://is2-ssl.mzstatic.com/a.png/480x480bb.webp")
        #expect(MotionShape.tall.still("https://is2-ssl.mzstatic.com/a.png/{w}x{h}{c}.{f}")?.absoluteString == "https://is2-ssl.mzstatic.com/a.png/480x640bb.webp")
        #expect(MotionShape.tall.still("https://example.com/a.png/{w}x{h}bb.jpg") == nil)
    }

    @Test func neverTakesAnotherEdition() throws {
        #expect(try tall(albums(album("SOS Deluxe: LANA", by: "SZA", video: "deluxe")), album: "SOS", artist: "SZA") == nil)
        #expect(try tall(albums(album("SOS", by: "SZA", video: "sos")), album: "SOS Deluxe", artist: "SZA") == nil)
    }

    @Test func readsSinglesAndEPsByTheirOwnName() throws {
        #expect(try tall(albums(album("Snooze - Single", by: "SZA", video: "single")), album: "Snooze", artist: "SZA") != nil)
        #expect(try tall(albums(album("Hitchhiker - EP", by: "SZA", video: "ep")), album: "Hitchhiker", artist: "SZA") != nil)
        #expect(MotionLookup.normalised("Beyoncé - Single") == "beyonce")
        #expect(MotionLookup.normalised("good days (Remix)") == MotionLookup.normalised("Good Days - Remix"))
    }

    @Test func needsTheTracksArtistInApplesArtist() throws {
        #expect(try tall(albums(album("SOS", by: "SZA", video: "sos")), album: "SOS", artist: "ABBA") == nil)
        #expect(try tall(albums(album("Good News", by: "Metro Boomin, Future & SZA", video: "joint")), album: "Good News", artist: "Future") != nil)
        #expect(try tall(albums(album("Bookends", by: "Simon & Garfunkel", video: "duo")), album: "Bookends", artist: "Simon & Garfunkel") != nil)
        #expect(try tall(albums(album("Christmas", by: "Flowers", video: "other")), album: "Christmas", artist: "Low") == nil)
    }

    @Test func matchesANameOfOnlySymbolsOnlyToItself() throws {
        #expect(try tall(albums(album("÷", by: "Ed Sheeran", video: "divide")), album: "+", artist: "Ed Sheeran") == nil)
        #expect(try tall(albums(album("÷", by: "Ed Sheeran", video: "divide")), album: "÷", artist: "Ed Sheeran") != nil)
        #expect(try tall(albums(album("÷ - Single", by: "Ed Sheeran", video: "divide")), album: "÷", artist: "Ed Sheeran") != nil, "a single by its own name")
        #expect(try tall(albums(album("÷", by: "+", video: "divide")), album: "÷", artist: "+") == nil, "an artist of only symbols")
    }

    @Test func dropsVideosOffTheAllowedHosts() throws {
        let elsewhere = #"{"attributes":{"name":"SOS","artistName":"SZA","editorialVideo":{"motionDetailTall":{"video":"https://example.com/tall.m3u8"}}}}"#
        #expect(try tall(albums(elsewhere, album("SOS", by: "SZA", video: "sos")), album: "SOS", artist: "SZA") == "https://mvod.itunes.apple.com/sos/tall.m3u8")
    }

    private func token(kid: String, issuer: String, expires: Int) -> String {
        [#"{"alg":"ES256","typ":"JWT","kid":"\#(kid)"}"#, #"{"iss":"\#(issuer)","iat":1793900708,"exp":\#(expires)}"#]
            .map { Data($0.utf8).base64URLEncodedString() }.joined(separator: ".") + ".MEUCIQDx-_sig"
    }

    @Test func picksTheWebPlayersTokenFromTheScript() async throws {
        let refused = token(kid: "97DQU9QUD6", issuer: "5IKPP2IECQ", expires: 1_799_948_708)
        // Payloads of different lengths, so the base64 padding left off differs.
        for expires in [1_799_948_708, 17_999_487_080] {
            let webPlay = token(kid: "WebPlayKid", issuer: "AMPWebPlay", expires: expires)
            let script = #"var a="\#(refused)";const b={token:"\#(webPlay)"},c="eyJnot a token";"#
            let found = try #require(try await AppleMusicCatalogue.webPlayToken(in: CountingChunks(script, chunkSize: 1024).stream))
            #expect(found.jwt == webPlay)
            #expect(found.expires == Date(timeIntervalSince1970: TimeInterval(expires)))
        }
        #expect(AppleMusicCatalogue.webPlayExpiry(refused) == nil)
        #expect(try await AppleMusicCatalogue.webPlayToken(in: CountingChunks("eyJ.eyJ.", chunkSize: 1024).stream) == nil)
    }

    @Test func migratesLegacyTokenOnceAndBacksOffOnNetworkFailures() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let cache = root.appending(path: "cache", directoryHint: .isDirectory)
        let durable = root.appending(path: "durable", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let legacyFile = cache.appending(path: "token")
        let durableFile = durable.appending(path: "token")
        let future = Int(Date.now.timeIntervalSince1970) + 3600
        let jwt = token(kid: "WebPlayKid", issuer: "AMPWebPlay", expires: future)
        try Data(jwt.utf8).write(to: legacyFile)

        let migrated = try #require(AppleMusicCatalogue.loadSavedToken(from: durableFile, legacyFile: legacyFile))
        #expect(migrated.jwt == jwt)
        #expect(FileManager.default.fileExists(atPath: durableFile.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: legacyFile.path(percentEncoded: false)))

        #expect(AppleMusicCatalogue.shouldBackOff(after: YTMError(.parse, "no token")))
        #expect(AppleMusicCatalogue.shouldBackOff(after: YTMError(URLError(.timedOut))))
        #expect(AppleMusicCatalogue.shouldBackOff(after: YTMError(URLError(.cannotConnectToHost))))
        #expect(AppleMusicCatalogue.shouldBackOff(after: YTMError(status: 503)))
        #expect(!AppleMusicCatalogue.shouldBackOff(after: CancellationError()))
        #expect(!AppleMusicCatalogue.shouldBackOff(after: YTMError.offline))
        #expect(!AppleMusicCatalogue.shouldBackOff(after: YTMError(URLError(.notConnectedToInternet))))
        #expect(!AppleMusicCatalogue.shouldBackOff(after: YTMError(URLError(.dataNotAllowed))))
        #expect(!AppleMusicCatalogue.shouldBackOff(after: YTMError(URLError(.internationalRoamingOff))))
        #expect(!AppleMusicCatalogue.shouldBackOff(after: YTMError(status: 429)))
        #expect(!AppleMusicCatalogue.shouldBackOff(after: URLError(.notConnectedToInternet)))
        #expect(!AppleMusicCatalogue.shouldBackOff(after: URLError(.dataNotAllowed)))
        #expect(!AppleMusicCatalogue.shouldBackOff(after: URLError(.internationalRoamingOff)))
        let constrained = URLError(.cannotConnectToHost, userInfo: [
            NSURLErrorNetworkUnavailableReasonKey: URLError.NetworkUnavailableReason.constrained.rawValue,
        ])
        #expect(!AppleMusicCatalogue.shouldBackOff(after: constrained))
        #expect(AppleMusicCatalogue.shouldBackOff(after: URLError(.timedOut)))
        #expect(!MotionLookup.shouldBackOffNetwork(after: HTTP.surfaced(constrained)), "a surfaced refusal keeps its reason")
    }

    @Test func streamsScriptPathAcrossChunkSeamsAndStopsEarly() async throws {
        let decoy = #"<script src="/assets/index~fake.js.map"></script>"#
        let target = #""/assets/index~B8RKPfmaCI.js""#
        let prefix = String(repeating: "x", count: 40)
            + #"<script nomodule src="/assets/index-legacy~Dq.js"></script>"#
            + decoy
            + "<script type=\"module\" src="
        let html = prefix + target + "></script>" + String(repeating: "z", count: 4096)

        // Cut right after `.js` in the `.js.map` decoy, inside the target path, and right before its closing quote
        let decoyJS = try #require(html.range(of: "index~fake.js")?.upperBound)
        let targetStart = try #require(html.range(of: target)?.lowerBound)
        let targetEnd = try #require(html.range(of: target)?.upperBound)
        let seams = [
            html.utf8.distance(from: html.startIndex, to: decoyJS),
            html.utf8.distance(from: html.startIndex, to: targetStart) + 8,
            html.utf8.distance(from: html.startIndex, to: targetStart) + 20,
            html.utf8.distance(from: html.startIndex, to: targetEnd) - 1,
            17,
        ]
        for chunkSize in seams {
            let chunks = CountingChunks(html, chunkSize: chunkSize)
            let found = try await AppleMusicCatalogue.scriptPath(in: chunks.stream)
            #expect(found == "/assets/index~B8RKPfmaCI.js")
            #expect(chunks.bytesRead < html.utf8.count)
        }

        // Respects safety byte cap when no match appears within limit
        let capped = CountingChunks(html, chunkSize: 32)
        #expect(try await AppleMusicCatalogue.scriptPath(in: capped.stream, limit: 64) == nil)
        #expect(capped.bytesRead <= 64)
    }

    @Test func streamsWebPlayTokenAcrossChunkSeamsAndStopsEarly() async throws {
        let expires = 1_799_948_708
        let refused = token(kid: "97DQU9QUD6", issuer: "5IKPP2IECQ", expires: expires)
        let webPlay = token(kid: "WebPlayKid", issuer: "AMPWebPlay", expires: expires)
        let script = #"var a="\#(refused)";"# + String(repeating: " ", count: 30)
            + #"const b={token:"\#(webPlay)"};"# + String(repeating: "z", count: 4096)

        let tokenStart = try #require(script.range(of: webPlay)?.lowerBound)
        let tokenEnd = try #require(script.range(of: webPlay)?.upperBound)
        let offset = script.utf8.distance(from: script.startIndex, to: tokenStart)
        let endOffset = script.utf8.distance(from: script.startIndex, to: tokenEnd)
        // Cut inside `eyJ`, inside the payload, mid-signature, and right before the closing quote
        let seams = [offset + 1, offset + 75, endOffset - 6, endOffset, 23]
        for chunkSize in seams {
            let chunks = CountingChunks(script, chunkSize: chunkSize)
            let found = try #require(try await AppleMusicCatalogue.webPlayToken(in: chunks.stream))
            #expect(found.jwt == webPlay)
            #expect(found.expires == Date(timeIntervalSince1970: TimeInterval(expires)))
            #expect(chunks.bytesRead < script.utf8.count)
        }
    }

    @Test func streamsSpotifyScriptURLAcrossChunkSeamsAndStopsEarly() async throws {
        let expected = "https://open.spotifycdn.com/cdn/build/web-player/web-player.1a2b3c4d.js"
        let decoys = [
            "https://open.spotifycdn.com/cdn/build/web-player/web-player.deadbeef.js.map",
            "https://open.spotifycdn.com/cdn/build/web-player/web-player.1111aaaa.json",
            "https://open.spotifycdn.com/cdn/build/web-player/web-player.2222bbbb.jsx",
            "https://open.spotifycdn.com/cdn/build/web-player/web-player.3333cccc.jsm",
        ]
        let html = #"<link href="https://open.spotifycdn.com/cdn/build/web-player/web-player.9f8e7d6c.css"/>"#
            + decoys.map { #"<link href="\#($0)"/>"# }.joined()
            + #"<script src="\#(expected)"></script>"#
            + String(repeating: "z", count: 4096)

        let decoyJS = try #require(html.range(of: "deadbeef.js")?.upperBound)
        let jsonJS = try #require(html.range(of: "1111aaaa.js")?.upperBound)
        let urlStart = try #require(html.range(of: expected)?.lowerBound)
        let urlEnd = try #require(html.range(of: expected)?.upperBound)
        let seams = [
            html.utf8.distance(from: html.startIndex, to: decoyJS),
            html.utf8.distance(from: html.startIndex, to: jsonJS),
            html.utf8.distance(from: html.startIndex, to: urlStart) + 25,
            html.utf8.distance(from: html.startIndex, to: urlEnd) - 5,
            html.utf8.distance(from: html.startIndex, to: urlEnd),
            19,
        ]
        for chunkSize in seams {
            let chunks = CountingChunks(html, chunkSize: chunkSize)
            let found = try await SpotifyCanvas.scriptURL(in: chunks.stream)
            #expect(found?.absoluteString == expected)
            #expect(chunks.bytesRead < html.utf8.count)
        }

        // Rejects non-.js extensions whole, and accepts standard URL terminators
        for bad in decoys {
            #expect(SpotifyCanvas.scriptURL(in: Data(#"<script src="\#(bad)"></script>"#.utf8), isFinal: true) == nil)
        }
        for terminator in ["\"", "'", "?", "#", ">", " ", "\n"] {
            #expect(SpotifyCanvas.scriptURL(in: Data((expected + terminator).utf8), isFinal: true)?.absoluteString == expected)
        }
        #expect(SpotifyCanvas.scriptURL(in: Data(expected.utf8), isFinal: true)?.absoluteString == expected)
    }

    @Test(.timeLimit(.minutes(1))) func bearerJoinsWiFiRetriesOnCellularAndCancelsWithLastWaiter() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let catalogue = AppleMusicCatalogue(storefront: "us", tokenFile: root.appending(path: "token"))
        let fresh = AppleMusicCatalogue.Token(jwt: "valid.jwt.sig", expires: .now.addingTimeInterval(3600), fetched: .now)

        // Cellular joins an in-flight Wi-Fi fetch and falls back to cellular when Wi-Fi fails offline
        let (wifiStarted, markWifiStarted) = AsyncStream<Void>.makeStream()
        let (releaseWifi, openWifi) = AsyncStream<Void>.makeStream()
        let calls = Mutex<[Bool]>([])
        let wifi = Task {
            await catalogue.bearer(cellular: false) { allowCellular in
                calls.withLock { $0.append(allowCellular) }
                markWifiStarted.yield()
                for await _ in releaseWifi { break }
                throw YTMError.offline
            }
        }
        for await _ in wifiStarted { break }
        let cellular = Task {
            await catalogue.bearer(cellular: true) { allowCellular in
                calls.withLock { $0.append(allowCellular) }
                return fresh
            }
        }
        try await waitFor { await catalogue.tokenFetches.waiterCount == 2 }
        let modesWhileWaiting = calls.withLock(\.self)
        #expect(modesWhileWaiting == [false], "cellular waits for the Wi-Fi fetch before trying its own")
        openWifi.finish()
        #expect(await wifi.value == nil)
        #expect(await cellular.value?.jwt == fresh.jwt)
        let modes = calls.withLock(\.self)
        #expect(modes == [false, true])

        // Cancelling the last waiter cancels the in-flight script download without triggering backoff
        let cancellable = AppleMusicCatalogue(storefront: "us", tokenFile: root.appending(path: "token2"))
        let (started, markStarted) = AsyncStream<Void>.makeStream()
        let (cancelled, markCancelled) = AsyncStream<Void>.makeStream()
        let doomed = Task {
            await cancellable.bearer(cellular: false) { _ in
                try await withTaskCancellationHandler {
                    markStarted.yield()
                    try await Task.sleep(for: .seconds(60))
                    return fresh
                } onCancel: {
                    markCancelled.finish()
                }
            }
        }
        for await _ in started { break }
        doomed.cancel()
        #expect(await doomed.value == nil)
        // Only ends once the last waiter's cancellation reaches the script fetch, the time limit catches a leak
        for await _ in cancelled {}
        let retried = await cancellable.bearer(cellular: false) { _ in fresh }
        #expect(retried?.jwt == fresh.jwt, "cancellation never sets backoff")
    }

    @Test func anImportAsksWhileCoversBackOff() async {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let catalogue = AppleMusicCatalogue(storefront: "us", tokenFile: file)
        let fresh = AppleMusicCatalogue.Token(jwt: "valid.jwt.sig", expires: .now.addingTimeInterval(3600), fetched: .now)
        #expect(await catalogue.bearer(cellular: true) { _ in throw YTMError(status: 500) } == nil)
        #expect(await catalogue.bearer(cellular: true) { _ in fresh } == nil, "a cover waits out the failure")
        let asked = await catalogue.bearer(cellular: true, asked: true) { _ in fresh }
        #expect(asked?.jwt == fresh.jwt, "a pasted link doesn't")
    }
}
