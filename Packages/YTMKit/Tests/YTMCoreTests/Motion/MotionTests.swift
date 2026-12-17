import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import YTMCore

private final class CancelFlag: Sendable {
    private let state = Mutex(false)

    var isSet: Bool {
        state.withLock { $0 }
    }

    func mark() {
        state.withLock { $0 = true }
    }
}

/// A tiny opaque frame, enough to stand in for a downloaded still
private func sampleStill() throws -> CGImage {
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try #require(CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    return try #require(context.makeImage())
}

/// Still fetches join by URL, so wait for every caller before letting the first one finish
private func waitForStillWaiters(_ count: Int, in motion: MotionArtwork) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while await motion.stillDownloads.waiterCount < count, ContinuousClock.now < deadline { await Task.yield() }
}

private final class CountingChunkStream: AsyncSequence, Sendable {
    typealias Element = Data

    private let data: Data
    private let chunkSize: Int
    private let consumed = Mutex(0)

    init(_ text: String, chunkSize: Int) {
        data = Data(text.utf8)
        self.chunkSize = Swift.max(1, chunkSize)
    }

    var bytesRead: Int {
        consumed.withLock { $0 }
    }

    func chunk(from offset: Int) -> Data? {
        guard offset < data.count else { return nil }
        let end = Swift.min(offset + chunkSize, data.count)
        let slice = data.subdata(in: offset..<end)
        consumed.withLock { $0 += slice.count }
        return slice
    }

    struct AsyncIterator: AsyncIteratorProtocol {
        let stream: CountingChunkStream
        var offset = 0

        mutating func next() async -> Data? {
            guard let chunk = stream.chunk(from: offset) else { return nil }
            offset += chunk.count
            return chunk
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(stream: self)
    }
}

@Suite struct HLSPlaylistTests {
    private let masterURL = URL(string: "https://mvod.itunes.apple.com/itunes-assets/HLSMusic112/v4/14/P524581047_default.m3u8")

    /// Shaped as Apple's: I-frame lines, average bandwidth before peak, HEVC and AVC ladders across shapes
    private let master = """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-INDEPENDENT-SEGMENTS


        #EXT-X-I-FRAME-STREAM-INF:AVERAGE-BANDWIDTH=692796,_AVG-BANDWIDTH=692796,BANDWIDTH=710556,VIDEO-RANGE=SDR,CODECS="avc1.64001f",RESOLUTION=2048x2732,URI="https://mvod.itunes.apple.com/a/trickPlay.iframe.m3u8"
        #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=680000,_AVG-BANDWIDTH=680000,BANDWIDTH=920000,VIDEO-RANGE=SDR,CLOSED-CAPTIONS=NONE,CODECS="hvc1.2.20000000.L93.B0",FRAME-RATE=24.000,RESOLUTION=540x720,STABLE-VARIANT-ID="h540"
        https://mvod.itunes.apple.com/a/hvc_540x720.m3u8
        #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1050000,_AVG-BANDWIDTH=1050000,BANDWIDTH=1300000,VIDEO-RANGE=SDR,CLOSED-CAPTIONS=NONE,CODECS="hvc1.2.20000000.L93.B0",FRAME-RATE=24.000,RESOLUTION=720x720,STABLE-VARIANT-ID="h720sq"
        https://mvod.itunes.apple.com/a/hvc_720x720.m3u8
        #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1400000,_AVG-BANDWIDTH=1400000,BANDWIDTH=1700000,VIDEO-RANGE=SDR,CLOSED-CAPTIONS=NONE,CODECS="avc1.640028",FRAME-RATE=24.000,RESOLUTION=720x960,STABLE-VARIANT-ID="a720"
        https://mvod.itunes.apple.com/a/avc_720x960.m3u8
        #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1350000,_AVG-BANDWIDTH=1350000,BANDWIDTH=1620000,VIDEO-RANGE=SDR,CLOSED-CAPTIONS=NONE,CODECS="hvc1.2.20000000.L120.B0",FRAME-RATE=24.000,RESOLUTION=720x960,STABLE-VARIANT-ID="h720_more"
        https://mvod.itunes.apple.com/a/hvc_720x960_more.m3u8
        #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1280000,_AVG-BANDWIDTH=1280000,BANDWIDTH=1590000,VIDEO-RANGE=SDR,CLOSED-CAPTIONS=NONE,CODECS="hvc1.2.20000000.L120.B0",FRAME-RATE=24.000,RESOLUTION=720x960,STABLE-VARIANT-ID="h720"
        https://mvod.itunes.apple.com/a/hvc_720x960.m3u8
        #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=2600000,_AVG-BANDWIDTH=2600000,BANDWIDTH=2829518,VIDEO-RANGE=SDR,CLOSED-CAPTIONS=NONE,CODECS="hvc1.2.20000000.L123.B0",FRAME-RATE=24.000,RESOLUTION=1078x1438,STABLE-VARIANT-ID="h1078"
        https://mvod.itunes.apple.com/a/hvc_1078x1438.m3u8
        #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=2900000,_AVG-BANDWIDTH=2900000,BANDWIDTH=12061404,VIDEO-RANGE=SDR,CLOSED-CAPTIONS=NONE,CODECS="hvc1.2.20000000.H150.B0",FRAME-RATE=24.000,RESOLUTION=2048x2732,STABLE-VARIANT-ID="big"
        https://mvod.itunes.apple.com/a/hvc_2048x2732.m3u8
        """

    private func chosen(_ text: String, shape: MotionShape = .tall, cellular: Bool = false) throws -> String? {
        try HLSPlaylist.variant(inMaster: text, at: #require(masterURL), shape: shape, cellular: cellular)?.absoluteString
    }

    @Test func appliesShapeAndCellularCaps() throws {
        #expect(try chosen(master, shape: .tall, cellular: false) == "https://mvod.itunes.apple.com/a/hvc_720x960.m3u8")
        #expect(try chosen(master, shape: .square, cellular: false) == "https://mvod.itunes.apple.com/a/hvc_720x720.m3u8")
        #expect(try chosen(master, shape: .tall, cellular: true) == "https://mvod.itunes.apple.com/a/hvc_540x720.m3u8")
        #expect(try chosen(master, shape: .square, cellular: true) == "https://mvod.itunes.apple.com/a/hvc_540x720.m3u8")
    }

    @Test func prefersAverageBandwidthOverPeakAndIgnoresIFrames() {
        let parsed = HLSPlaylist.variants(in: master)
        let big = parsed.last
        #expect(big?.bandwidth == 2_900_000)
        #expect(big?.pixels == 2048 * 2732 && big?.isHEVC == true)
        #expect(parsed.count == 7, "I-frame playlists are not variants")
    }

    @Test func prefersHEVCOverHigherResolutionAVC() throws {
        let playlist = """
            #EXTM3U
            #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1450000,BANDWIDTH=1600000,VIDEO-RANGE=SDR,CODECS="avc1.640028",FRAME-RATE=24.000,RESOLUTION=720x960
            https://mvod.itunes.apple.com/a/avc_720x960.m3u8
            #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=820000,BANDWIDTH=1000000,VIDEO-RANGE=SDR,CODECS="hev1.1.6.L93.B0",FRAME-RATE=24.000,RESOLUTION=540x720
            https://mvod.itunes.apple.com/a/hev_540x720.m3u8
            """
        #expect(try chosen(playlist, shape: .tall, cellular: false) == "https://mvod.itunes.apple.com/a/hev_540x720.m3u8")
    }

    @Test func prefersVideoOnlySDRStandardFrameRateAndWidensGracefully() throws {
        let mixed = """
            #EXTM3U
            #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1200000,BANDWIDTH=1400000,VIDEO-RANGE=PQ,CODECS="hvc1.2.4.L120.B0",FRAME-RATE=24.000,RESOLUTION=720x960
            https://mvod.itunes.apple.com/a/hdr.m3u8
            #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1200000,BANDWIDTH=1400000,VIDEO-RANGE=SDR,CODECS="hvc1.2.4.L120.B0,mp4a.40.2",FRAME-RATE=24.000,RESOLUTION=720x960
            https://mvod.itunes.apple.com/a/muxed.m3u8
            #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1200000,BANDWIDTH=1400000,VIDEO-RANGE=SDR,CODECS="hvc1.2.4.L120.B0",FRAME-RATE=60.000,RESOLUTION=720x960
            https://mvod.itunes.apple.com/a/highfps.m3u8
            #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=900000,BANDWIDTH=1100000,VIDEO-RANGE=SDR,CODECS="hvc1.2.4.L93.B0",FRAME-RATE=30.000,RESOLUTION=540x720
            https://mvod.itunes.apple.com/a/clean.m3u8
            """
        #expect(try chosen(mixed, shape: .tall, cellular: false) == "https://mvod.itunes.apple.com/a/clean.m3u8")

        // When only HDR/audio/high-fps fit the cap, widens and still prefers video-only SDR over muxed/HDR
        let widenedTraits = """
            #EXTM3U
            #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1200000,BANDWIDTH=1400000,VIDEO-RANGE=HLG,CODECS="hvc1.2.4.L120.B0",FRAME-RATE=24.000,RESOLUTION=720x960
            https://mvod.itunes.apple.com/a/hlg.m3u8
            #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1200000,BANDWIDTH=1400000,VIDEO-RANGE=SDR,CODECS="hvc1.2.4.L120.B0,ec-3",FRAME-RATE=24.000,RESOLUTION=720x960
            https://mvod.itunes.apple.com/a/audio.m3u8
            #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1200000,BANDWIDTH=1400000,VIDEO-RANGE=SDR,CODECS="hvc1.2.4.L120.B0",FRAME-RATE=60.000,RESOLUTION=720x960
            https://mvod.itunes.apple.com/a/fps60.m3u8
            """
        #expect(try chosen(widenedTraits, shape: .tall, cellular: false) == "https://mvod.itunes.apple.com/a/fps60.m3u8")

        // When no variant fits maxEdge, widens resolution while respecting bandwidth cap
        let highResOnly = """
            #EXTM3U
            #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1400000,BANDWIDTH=1600000,VIDEO-RANGE=SDR,CODECS="hvc1.2.4.L123.B0",FRAME-RATE=24.000,RESOLUTION=1080x1440
            https://mvod.itunes.apple.com/a/hvc_1080.m3u8
            #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=2600000,BANDWIDTH=2900000,VIDEO-RANGE=SDR,CODECS="hvc1.2.4.L150.B0",FRAME-RATE=24.000,RESOLUTION=2048x2732
            https://mvod.itunes.apple.com/a/hvc_2048.m3u8
            """
        #expect(try chosen(highResOnly, shape: .tall, cellular: false) == "https://mvod.itunes.apple.com/a/hvc_1080.m3u8")
    }

    @Test func takesTheSmallestWithNoneUnderTheCap() throws {
        let over = """
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=7184476,CODECS="hvc1.2.20000000.H150.B0",RESOLUTION=2048x2732
            hvc_2048x2732.m3u8
            #EXT-X-STREAM-INF:BANDWIDTH=4001233,CODECS="avc1.640028",RESOLUTION=1078x1438
            avc_1078x1438.m3u8
            """
        #expect(try chosen(over) == "https://mvod.itunes.apple.com/itunes-assets/HLSMusic112/v4/14/avc_1078x1438.m3u8", "relative URIs resolve")
        #expect(try chosen("#EXTM3U\n") == nil)
    }

    @Test func splitsAttributesOnlyOutsideQuotes() {
        let found = HLSPlaylist.attributes(#"CODECS="avc1.640028,mp4a.40.2",RESOLUTION=1078x1438,URI="a.mp4""#)
        #expect(found["CODECS"] == "avc1.640028,mp4a.40.2" && found["RESOLUTION"] == "1078x1438" && found["URI"] == "a.mp4")

        let spaced = HLSPlaylist.attributes(#" CODECS="avc1.640028,mp4a.40.2", RESOLUTION =1078x1438,  URI="a.mp4""#)
        #expect(spaced["CODECS"] == "avc1.640028,mp4a.40.2" && spaced["RESOLUTION"] == "1078x1438" && spaced["URI"] == "a.mp4")

        let paddedValue = HLSPlaylist.attributes(#" URI = "a.mp4" , CODECS = "hvc1.2.4.L93.B0" , BANDWIDTH = 900000 "#)
        #expect(paddedValue["URI"] == "a.mp4" && paddedValue["CODECS"] == "hvc1.2.4.L93.B0" && paddedValue["BANDWIDTH"] == "900000")
    }

    @Test func trimsLinesRequiresPositiveBandwidthAndExcludesAudioOnlyVariants() throws {
        let playlist = [
            "#EXTM3U",
            "   ",
            #"#EXT-X-STREAM-INF:BANDWIDTH=0,CODECS="hvc1.2.4.L93.B0",RESOLUTION=540x720"#,
            "zero.m3u8",
            #"#EXT-X-STREAM-INF:BANDWIDTH=128000,CODECS="mp4a.40.2""#,
            "audio_only.m3u8",
            #"#EXT-X-STREAM-INF:BANDWIDTH=256000,CODECS="ec-3""#,
            "atmos_only.m3u8",
            #"#EXT-X-STREAM-INF:BANDWIDTH=190000,CODECS="opus""#,
            "opus_only.m3u8",
            #"  #EXT-X-STREAM-INF:BANDWIDTH=1800000,CODECS="hvc1.2.4.L120.B0",RESOLUTION=720x960  "#,
            "   ",
            "  video_720.m3u8  ",
        ].joined(separator: "\n")
        let parsed = HLSPlaylist.variants(in: playlist)
        #expect(parsed.count == 1 && parsed.first?.uri == "video_720.m3u8")
        // On cellular fallback (>900 kbps), still picks the video variant instead of an audio-only stream
        #expect(try chosen(playlist, shape: .tall, cellular: true) == "https://mvod.itunes.apple.com/itunes-assets/HLSMusic112/v4/14/video_720.m3u8")

        // Audio-only playlist alone yields no moving artwork variant
        let audioOnly = """
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=128000,CODECS="mp4a.40.2"
            audio.m3u8
            """
        #expect(try chosen(audioOnly, shape: .tall, cellular: true) == nil)

        // Unlabelled variant without resolution never beats a video variant with resolution on cellular fallback
        let unlabelledAndVideo = """
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=128000
            mystery.m3u8
            #EXT-X-STREAM-INF:BANDWIDTH=1800000,CODECS="hvc1.2.4.L120.B0",RESOLUTION=720x960
            real_video.m3u8
            """
        #expect(try chosen(unlabelledAndVideo, shape: .tall, cellular: true) == "https://mvod.itunes.apple.com/itunes-assets/HLSMusic112/v4/14/real_video.m3u8")

        // Trims whitespace and ignores blank lines in media playlists too
        let paddedVariant = [
            "#EXTM3U",
            #"  #EXT-X-MAP: URI = "P524581047_Anull_video_gr565_sdr_1078x1438_-.mp4" , BYTERANGE = "985@0"  "#,
            "   ",
            "#EXTINF:2.8,",
            "  #EXT-X-BYTERANGE: 947221@985  ",
            "  P524581047_Anull_video_gr565_sdr_1078x1438_-.mp4  ",
            "   ",
        ].joined(separator: "\n")
        let resolved = try #require(try media(paddedVariant))
        #expect(resolved.url.absoluteString == clip && resolved.byteEnd == 948_206)
    }

    private let variantURL = URL(string: "https://mvod.itunes.apple.com/itunes-assets/HLSMusic112/v4/d3/P524581047_Anull_video_gr565_sdr_1078x1438_-.m3u8")
    private let clip = "https://mvod.itunes.apple.com/itunes-assets/HLSMusic112/v4/d3/P524581047_Anull_video_gr565_sdr_1078x1438_-.mp4"

    private func media(_ text: String) throws -> HLSPlaylist.MediaFile? {
        try HLSPlaylist.mediaFile(inVariant: text, at: #require(variantURL))
    }

    @Test func findsTheOneFileAndByteRangeEnd() throws {
        let variant = """
            #EXTM3U
            #EXT-X-TARGETDURATION:3
            #EXT-X-VERSION:7
            #EXT-X-PLAYLIST-TYPE:VOD
            #EXT-X-MAP:URI="P524581047_Anull_video_gr565_sdr_1078x1438_-.mp4",BYTERANGE="985@0"
            #EXTINF:2.83333,\t
            #EXT-X-BYTERANGE:947221@985
            P524581047_Anull_video_gr565_sdr_1078x1438_-.mp4
            #EXTINF:2.87500,\t
            #EXT-X-BYTERANGE:958168@948206
            P524581047_Anull_video_gr565_sdr_1078x1438_-.mp4
            #EXT-X-ENDLIST
            """
        let ranged = try #require(try media(variant))
        #expect(ranged.url.absoluteString == clip)
        #expect(ranged.byteEnd == 1_906_374)
        #expect(MotionArtwork.mediaRequest(for: ranged, cellular: false).value(forHTTPHeaderField: "Range") == "bytes=0-1906373")

        // Continuation byte range without explicit @offset resumes after previous segment
        let continuation = """
            #EXTM3U
            #EXT-X-MAP:URI="P524581047_Anull_video_gr565_sdr_1078x1438_-.mp4",BYTERANGE="985"
            #EXTINF:2.8,
            #EXT-X-BYTERANGE:947221@985
            P524581047_Anull_video_gr565_sdr_1078x1438_-.mp4
            #EXTINF:2.8,
            #EXT-X-BYTERANGE:958168
            P524581047_Anull_video_gr565_sdr_1078x1438_-.mp4
            """
        #expect(try media(continuation)?.byteEnd == 1_906_374)

        let unranged = try #require(try media("#EXTM3U\n#EXTINF:2.8,\nP524581047_Anull_video_gr565_sdr_1078x1438_-.mp4\n"))
        #expect(unranged.url.absoluteString == clip && unranged.byteEnd == nil, "without ranges")
        #expect(MotionArtwork.mediaRequest(for: unranged, cellular: false).value(forHTTPHeaderField: "Range") == nil)

        // Mixed ranged and unranged falls back to downloading the whole file
        let mixed = """
            #EXTM3U
            #EXT-X-MAP:URI="P524581047_Anull_video_gr565_sdr_1078x1438_-.mp4",BYTERANGE="985@0"
            #EXTINF:2.8,
            P524581047_Anull_video_gr565_sdr_1078x1438_-.mp4
            """
        #expect(try media(mixed)?.byteEnd == nil)
        #expect(try media("#EXTM3U\n#EXTINF:2.8,\nseg1.mp4\n#EXTINF:2.8,\nseg2.mp4\n") == nil, "several files")

        // A map-only playlist with zero media segments must not clamp the download to the init header
        let mapOnly = """
            #EXTM3U
            #EXT-X-MAP:URI="P524581047_Anull_video_gr565_sdr_1078x1438_-.mp4",BYTERANGE="985@0"
            """
        let headerOnly = try #require(try media(mapOnly))
        #expect(headerOnly.url.absoluteString == clip && headerOnly.byteEnd == nil)

        // Oversized byteEnd is capped in the Range header, and oversized or empty downloaded clips are rejected
        let huge = HLSPlaylist.MediaFile(url: try #require(URL(string: clip)), byteEnd: MotionArtwork.maxClipBytes + 10_000)
        #expect(
            MotionArtwork.mediaRequest(for: huge, cellular: false).value(forHTTPHeaderField: "Range")
                == "bytes=0-\(MotionArtwork.maxClipBytes - 1)"
        )
        let tempDir = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let okFile = tempDir.appending(path: "ok.mp4")
        let tooBigFile = tempDir.appending(path: "big.mp4")
        let emptyFile = tempDir.appending(path: "empty.mp4")
        try Data(count: 100).write(to: okFile)
        try Data(count: 101).write(to: tooBigFile)
        try Data().write(to: emptyFile)
        try MotionArtwork.validateDownloadedClip(okFile, expectedMaxBytes: 100)
        #expect(throws: YTMError(status: 413)) { try MotionArtwork.validateDownloadedClip(tooBigFile, expectedMaxBytes: 100) }
        #expect(throws: YTMError.unreadable) { try MotionArtwork.validateDownloadedClip(emptyFile, expectedMaxBytes: 100) }
    }
}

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

    @Test func picksTheWebPlayersTokenFromTheScript() throws {
        let refused = token(kid: "97DQU9QUD6", issuer: "5IKPP2IECQ", expires: 1_799_948_708)
        // Payloads of different lengths, so the base64 padding left off differs.
        for expires in [1_799_948_708, 17_999_487_080] {
            let webPlay = token(kid: "WebPlayKid", issuer: "AMPWebPlay", expires: expires)
            let script = #"var a="\#(refused)";const b={token:"\#(webPlay)"},c="eyJnot a token";"#
            let found = try #require(AppleMusicCatalogue.webPlayToken(in: Data(script.utf8)))
            #expect(found.jwt == webPlay)
            #expect(found.expires == Date(timeIntervalSince1970: TimeInterval(expires)))
        }
        #expect(AppleMusicCatalogue.webPlayExpiry(refused) == nil)
        #expect(AppleMusicCatalogue.webPlayToken(in: Data("eyJ.eyJ.".utf8)) == nil)
    }

    @Test func findsThePlayersModuleScript() {
        let page = #"<link rel="stylesheet" href="/assets/index~Cz.css"><script nomodule src="/assets/index-legacy~Dq.js"></script><script type="module" crossorigin src="/assets/index~B8RKPfmaCI.js"></script>"#
        #expect(AppleMusicCatalogue.scriptPath(inPage: page) == "/assets/index~B8RKPfmaCI.js")
        #expect(AppleMusicCatalogue.scriptPath(inPage: "<html></html>") == nil)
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

        #expect(MotionLookup.shouldBackOffNetwork(after: YTMError(URLError(.timedOut))))
        #expect(MotionLookup.shouldBackOffNetwork(after: YTMError(status: 503)))
        #expect(!MotionLookup.shouldBackOffNetwork(after: YTMError.offline))
        #expect(!MotionLookup.shouldBackOffNetwork(after: YTMError(status: 429)))
        #expect(!MotionLookup.shouldBackOffNetwork(after: constrained))
        #expect(!MotionLookup.shouldBackOffNetwork(after: HTTP.surfaced(constrained)), "a surfaced refusal keeps its reason")
        #expect(!MotionLookup.shouldBackOffNetwork(after: CancellationError()))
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
            let stream = CountingChunkStream(html, chunkSize: chunkSize)
            let found = try await AppleMusicCatalogue.scriptPath(in: stream)
            #expect(found == "/assets/index~B8RKPfmaCI.js")
            #expect(stream.bytesRead < html.utf8.count)
        }

        // Respects safety byte cap when no match appears within limit
        let capped = CountingChunkStream(html, chunkSize: 32)
        #expect(try await AppleMusicCatalogue.scriptPath(in: capped, limit: 64) == nil)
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
            let stream = CountingChunkStream(script, chunkSize: chunkSize)
            let found = try #require(try await AppleMusicCatalogue.webPlayToken(in: stream))
            #expect(found.jwt == webPlay)
            #expect(found.expires == Date(timeIntervalSince1970: TimeInterval(expires)))
            #expect(stream.bytesRead < script.utf8.count)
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
            let stream = CountingChunkStream(html, chunkSize: chunkSize)
            let found = try await SpotifyCanvas.scriptURL(in: stream)
            #expect(found?.absoluteString == expected)
            #expect(stream.bytesRead < html.utf8.count)
        }

        // Rejects non-.js extensions whole, and accepts standard URL terminators
        for bad in decoys {
            #expect(SpotifyCanvas.scriptURL(inPage: #"<script src="\#(bad)"></script>"#) == nil)
        }
        for terminator in ["\"", "'", "?", "#", ">", " ", "\n"] {
            #expect(SpotifyCanvas.scriptURL(inPage: expected + terminator)?.absoluteString == expected)
        }
        #expect(SpotifyCanvas.scriptURL(inPage: expected)?.absoluteString == expected)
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
        // The shared token fetch is private, so give the cellular caller a moment to join it
        try await Task.sleep(for: .milliseconds(20))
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
}

@Suite struct MotionArtworkTests {
    @Test func namesClipsInsideTheirFolderOnly() {
        #expect(MotionArtwork.clipName("MPREb_4pL8gzRtw1p", "tall") == "MPREb_4pL8gzRtw1p-tall")
        #expect(MotionArtwork.clipName("../../x/y", "square") == "xy-square")
        #expect(MotionArtwork.clipName("/..", "canvas") == nil)
    }

    @Test func trimsTheClipsUsedLongestAgoButNeverTheOneJustKept() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Kept is the oldest, so only its being kept saves it.
        let names = ["kept", "old", "newer", "newest"]
        for (age, name) in names.enumerated() {
            let file = folder.appending(path: "\(name).mp4")
            try Data(count: 100).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(age))], ofItemAtPath: file.path)
        }
        // A still goes with its clip, even one used since, and is kept with it.
        for (age, name) in [(0.0, "kept"), (2.5, "old")] {
            let still = folder.appending(path: "\(name).jpg")
            try Data(count: 10).write(to: still)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: age)], ofItemAtPath: still.path)
        }
        try Data(count: 500).write(to: folder.appending(path: "token"))
        MotionArtwork.trim(folder, keeping: folder.appending(path: "kept.jpg"), limit: 250)
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(left == ["kept.jpg", "kept.mp4", "newest.mp4", "token"])
    }

    @Test func placesClipAtomicallyOverExistingFile() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = folder.appending(path: "x-square.mp4")
        let incoming = folder.appending(path: "incoming.mp4")
        try Data(count: 10).write(to: kept)
        try Data(count: 20).write(to: incoming)
        try MotionArtwork.place(incoming, at: kept)
        #expect(try Data(contentsOf: kept).count == 20)
        #expect(!FileManager.default.fileExists(atPath: incoming.path(percentEncoded: false)))
    }

    @Test func keptIsOnlyAClipAlreadyOnThePhone() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let motion = MotionArtwork(directory: folder, storefront: "us")
        let track = Track(id: "t", title: "t", album: AlbumRef(id: "MPREb_x", name: "x"))
        let tall = try #require(await motion.source(.tall, for: track, fetching: false, cellular: false))
        let square = try #require(await motion.source(.square, for: track, fetching: false, cellular: false))
        #expect(tall.name == "MPREb_x-tall" && square.name == "MPREb_x-square")
        #expect(await motion.kept(tall) == nil)
        let file = folder.appending(path: "MPREb_x-tall.mp4")
        try Data(count: 10).write(to: file)
        #expect(await motion.kept(tall) == file)
        #expect(await motion.kept(square) == nil)
        #expect(await motion.source(.tall, for: Track(id: "u", title: "u"), fetching: false, cellular: false) == nil)
    }

    @Test func clearingTakesOnlyClipsAndStillsNeverTheMissesOrSignIns() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = ["misses.json", "token", "spotify.json"]
        for name in kept + ["x-canvas3x4.mp4", "x-canvas3x4.jpg"] { try Data("x".utf8).write(to: folder.appending(path: name)) }
        let motion = MotionArtwork(directory: folder, storefront: "us")
        let counted = await motion.clipBytes()
        #expect(counted > 0 && counted < folder.folderBytes(), "only the clip and its still count")
        await motion.clearClips()
        #expect(await motion.clipBytes() == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted() == kept.sorted())
    }

    @Test func clearsClipsLeavesMissesAndCoalescesConcurrentStillDownloads() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let motion = MotionArtwork(directory: folder, storefront: "us")
        let stillURL = try #require(URL(string: "https://is1-ssl.mzstatic.com/image/thumb/a/480x640bb.webp"))
        let outFile = folder.appending(path: "a-tall.jpg")
        let sample = try sampleStill()
        let (started, markStarted) = AsyncStream<Void>.makeStream()
        let (release, openRelease) = AsyncStream<Void>.makeStream()
        let runs = Mutex(0)

        let first = Task {
            await motion.fetchStill(stillURL, to: outFile, cellular: false) { _, _, _, _ in
                runs.withLock { $0 += 1 }
                markStarted.yield()
                for await _ in release { break }
                return sample
            }
        }
        for await _ in started { break }
        let second = Task {
            await motion.fetchStill(stillURL, to: outFile, cellular: true) { _, _, _, _ in
                runs.withLock { $0 += 1 }
                return sample
            }
        }
        await waitForStillWaiters(2, in: motion)
        openRelease.finish()
        let images = await [first.value, second.value]
        let runCount = runs.withLock(\.self)
        #expect(images[0]?.width == 4 && images[1]?.width == 4)
        #expect(runCount == 1, "simultaneous still fetches share one download")

        // Stills only trim periodically rather than enumerating the folder on every tiny write
        await motion.resetStillTrimCount()
        for _ in 1..<MotionArtwork.stillTrimInterval {
            let trims = await motion.shouldTrimAfterStill()
            #expect(!trims)
        }
        let trimsOnInterval = await motion.shouldTrimAfterStill()
        #expect(trimsOnInterval)
    }

    @Test func anUploadHasNone() async {
        let motion = MotionArtwork(directory: URL.temporaryDirectory.appending(path: UUID().uuidString), storefront: "us")
        let upload = Track(id: "t", title: "t", album: AlbumRef(id: "MPREb_x", name: "x"), isUpload: true)
        for shape in MotionShape.allCases {
            #expect(await motion.source(shape, for: upload, fetching: true, cellular: false) == nil)
        }
    }

    @Test func anEpisodeHasNone() async {
        let motion = MotionArtwork(directory: URL.temporaryDirectory.appending(path: UUID().uuidString), storefront: "us")
        let episode = Track(
            id: "ep1", title: "Episode 1", artists: [ArtistRef(id: nil, name: "Host")],
            album: AlbumRef(id: "MPREb_show", name: "Show"), episode: "12 min"
        )
        #expect(episode.isEpisode)
        for shape in MotionShape.allCases {
            #expect(await motion.source(shape, for: episode, fetching: true, cellular: true) == nil)
        }
    }

    /// `misses.json` once a save satisfying `landed` has reached disk, nil if none does within five seconds
    private func savedMisses(in folder: URL, until landed: ([String: Date]) -> Bool) async -> [String: Date]? {
        let file = folder.appending(path: "misses.json")
        for _ in 0..<250 {
            if let data = try? Data(contentsOf: file),
               let saved = try? JSONDecoder().decode([String: Date].self, from: data),
               landed(saved) {
                return saved
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    @Test func persistsNegativeLookupsAcrossInstancesAndExpiresTTL() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let now = Date.now
        let first = MotionArtwork(directory: folder, storefront: "us", missSaveDelay: .milliseconds(10))
        await first.recordMiss("MPREb_missed", now: now)
        _ = try #require(await savedMisses(in: folder) { $0["MPREb_missed"] != nil })

        let missesFile = folder.appending(path: "misses.json")

        // Fresh instance loads persisted miss and skips network lookup
        let second = MotionArtwork(directory: folder, storefront: "us")
        #expect(await second.isMissed("MPREb_missed", now: now.addingTimeInterval(60)))
        let track = Track(
            id: "t1", title: "Song", artists: [ArtistRef(id: nil, name: "Artist")],
            album: AlbumRef(id: "MPREb_missed", name: "Album")
        )
        let source = try #require(await second.source(.tall, for: track, fetching: false, cellular: false))
        #expect(await second.video(source, cellular: false) == nil)

        // Past the 14-day TTL, the miss expires cleanly
        let expiredAt = now.addingTimeInterval(MotionArtwork.missTTL + 1)
        let third = MotionArtwork(directory: folder, storefront: "us")
        #expect(!(await third.isMissed("MPREb_missed", now: expiredAt)))
        #expect(!(await second.isMissed("MPREb_missed", now: expiredAt)))

        // Corrupt misses.json is tolerated without failing
        try Data("{not json".utf8).write(to: missesFile)
        let fourth = MotionArtwork(directory: folder, storefront: "us")
        #expect(!(await fourth.isMissed("MPREb_missed")))
    }

    @Test func evictsLeastRecentlyUsedPersistedMissesAtLimit() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let now = Date.now
        let motion = MotionArtwork(directory: folder, storefront: "us", missSaveDelay: .milliseconds(50))
        for index in 0..<MotionArtwork.missLimit {
            await motion.recordMiss("k\(index)", now: now)
        }
        // Touch k0 so k1 becomes the least recently used key
        #expect(await motion.isMissed("k0", now: now))
        await motion.recordMiss("overflow", now: now)

        #expect(await motion.isMissed("k0", now: now))
        #expect(!(await motion.isMissed("k1", now: now)))
        #expect(await motion.isMissed("overflow", now: now))

        let saved = try #require(await savedMisses(in: folder) { $0["overflow"] != nil })
        #expect(saved.count == MotionArtwork.missLimit)
        #expect(saved["k0"] != nil && saved["k1"] == nil && saved["overflow"] != nil)
    }

    @Test func migratesSpotifyConfigFromLegacyCachesPath() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let cache = root.appending(path: "cache", directoryHint: .isDirectory)
        let durable = root.appending(path: "durable", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let legacyFile = cache.appending(path: "spotify.json")
        let durableFile = durable.appending(path: "spotify.json")
        let expected = SpotifyCanvas.Config(version: 19, secret: "abc", search: String(repeating: "a", count: 64))
        try JSONEncoder().encode(expected).write(to: legacyFile)

        let loaded = await SpotifyCanvas.load(durableFile, legacyFile: legacyFile)
        #expect(loaded == expected)
        #expect(FileManager.default.fileExists(atPath: durableFile.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: legacyFile.path(percentEncoded: false)))
    }

    @Test func forgetCanvasesCancelsInFlightAndNeverPoisonsMisses() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let motion = MotionArtwork(directory: folder, storefront: "us")
        await motion.recordMiss("spotify stale")
        await motion.recordMiss("MPREb_keep")

        let (started, markStarted) = AsyncStream<Void>.makeStream()
        let cancelled = CancelFlag()

        let inFlight = Task {
            await motion.lookup("spotify racing") {
                await withTaskCancellationHandler {
                    markStarted.yield()
                    markStarted.finish()
                    try? await Task.sleep(for: .seconds(60))
                    // Return an empty miss map even after cancellation to verify stale lookups never poison misses
                    return [:] as [MotionShape: MotionCover]
                } onCancel: {
                    cancelled.mark()
                }
            }
        }

        for await _ in started {}
        await motion.forgetCanvases()

        #expect(await inFlight.value == nil)
        #expect(cancelled.isSet)
        #expect(!(await motion.isMissed("spotify racing")))
        #expect(!(await motion.isMissed("spotify stale")))
        #expect(await motion.isMissed("MPREb_keep"))
    }

    @Test func debouncesRapidMissWrites() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let missesFile = folder.appending(path: "misses.json")
        let motion = MotionArtwork(directory: folder, storefront: "us", missSaveDelay: .milliseconds(80))
        await motion.recordMiss("m1")
        await motion.recordMiss("m2")
        await motion.recordMiss("m3")
        #expect(!FileManager.default.fileExists(atPath: missesFile.path(percentEncoded: false)))

        let saved = try #require(await savedMisses(in: folder) { _ in true })
        #expect(Set(saved.keys) == ["m1", "m2", "m3"])
    }

    @Test(.timeLimit(.minutes(1))) func cellularStillRetriesAfterWiFiNilAndDistinctFilesStaySeparate() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let motion = MotionArtwork(directory: folder, storefront: "us")
        let stillURL = try #require(URL(string: "https://is1-ssl.mzstatic.com/image/thumb/retry/480x640bb.webp"))
        let fileA = folder.appending(path: "a-tall.jpg")
        let fileB = folder.appending(path: "b-tall.jpg")
        let sample = try sampleStill()

        // Cellular caller joins Wi-Fi fetch and retries on cellular when Wi-Fi returns nil
        let (wifiStarted, markWifiStarted) = AsyncStream<Void>.makeStream()
        let (releaseWifi, openWifi) = AsyncStream<Void>.makeStream()
        let modes = Mutex<[Bool]>([])
        let wifi = Task {
            await motion.fetchStill(stillURL, to: fileA, cellular: false) { _, _, _, allowCellular in
                modes.withLock { $0.append(allowCellular) }
                markWifiStarted.yield()
                for await _ in releaseWifi { break }
                return nil
            }
        }
        for await _ in wifiStarted { break }
        let cellular = Task {
            await motion.fetchStill(stillURL, to: fileA, cellular: true) { _, _, _, allowCellular in
                modes.withLock { $0.append(allowCellular) }
                return sample
            }
        }
        await waitForStillWaiters(2, in: motion)
        openWifi.finish()
        #expect(await wifi.value == nil)
        #expect(await cellular.value?.width == 4, "cellular retries after joined Wi-Fi fetch returns nil")
        let attempts = modes.withLock(\.self)
        #expect(attempts == [false, true])

        // Two albums sharing a preview URL still write both destination files
        let writtenFiles = Mutex<[URL]>([])
        let (firstStarted, markFirstStarted) = AsyncStream<Void>.makeStream()
        let (releaseFirst, openFirst) = AsyncStream<Void>.makeStream()
        let firstAlbum = Task {
            await motion.fetchStill(stillURL, to: fileA, cellular: false) { _, file, _, _ in
                writtenFiles.withLock { $0.append(file) }
                markFirstStarted.yield()
                for await _ in releaseFirst { break }
                return sample
            }
        }
        for await _ in firstStarted { break }
        let secondAlbum = await motion.fetchStill(stillURL, to: fileB, cellular: false) { _, file, _, _ in
            writtenFiles.withLock { $0.append(file) }
            return sample
        }
        openFirst.finish()
        let firstImage = await firstAlbum.value
        let written = writtenFiles.withLock(\.self)
        #expect(firstImage?.width == 4 && secondAlbum?.width == 4)
        #expect(Set(written) == [fileA, fileB])
    }
}
