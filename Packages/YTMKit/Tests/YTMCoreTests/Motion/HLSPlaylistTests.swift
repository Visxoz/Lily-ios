import Foundation
import Testing
@testable import YTMCore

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
