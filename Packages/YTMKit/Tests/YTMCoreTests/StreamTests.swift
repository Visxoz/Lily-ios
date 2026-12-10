import Foundation
import Testing
@testable import YTMCore

/// Googlevideo URLs throughout, as the resolver only takes URLs on the allowlist.
@Suite struct StreamTests {
    private func response(_ formats: String...) throws -> JSON {
        try JSON(data: Data("""
            {"playabilityStatus":{"status":"OK"},
             "streamingData":{"adaptiveFormats":[\(formats.joined(separator: ","))]},
             "playerConfig":{"audioConfig":{"loudnessDb":-2.5}}}
            """.utf8))
    }

    private func stream(_ json: JSON, maxKbps: Int? = nil) throws -> ResolvedStream {
        try StreamResolver.stream(in: json, userAgent: "test", maxKbps: maxKbps)
    }

    private let aac = #"{"itag":140,"url":"https://r1.googlevideo.com/140?expire=1800000000","mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":137064,"contentLength":"5983881","approxDurationMs":"369626"}"#
    private let opus = #"{"itag":251,"url":"https://r1.googlevideo.com/251","mimeType":"audio/webm; codecs=\"opus\"","bitrate":146460,"contentLength":"6214234","approxDurationMs":"369641","loudnessDb":4.5}"#
    private let opusDrc = #"{"itag":251,"url":"https://r1.googlevideo.com/drc","mimeType":"audio/webm; codecs=\"opus\"","bitrate":150000,"isDrc":true}"#
    private let opusLow = #"{"itag":249,"url":"https://r1.googlevideo.com/249","mimeType":"audio/webm; codecs=\"opus\"","bitrate":52000}"#
    private let video = #"{"itag":248,"url":"https://r1.googlevideo.com/248","mimeType":"video/webm; codecs=\"vp9\"","bitrate":2000000}"#
    private let premium = #"{"itag":774,"signatureCipher":"s=abc&sp=sig&url=https%3A%2F%2Fr1.googlevideo.com%2F774","mimeType":"audio/webm; codecs=\"opus\"","bitrate":260000}"#
    private let heAAC = #"{"itag":139,"url":"https://r1.googlevideo.com/139","mimeType":"audio/mp4; codecs=\"mp4a.40.5\"","bitrate":50000}"#
    private let surround = #"{"itag":258,"url":"https://r1.googlevideo.com/258","mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":384000,"audioChannels":6}"#

    @Test func prefersOpus() throws {
        let stream = try stream(response(aac, opus, opusDrc, video))
        #expect(stream.url.absoluteString == "https://r1.googlevideo.com/251")
        #expect(stream.codec == .opus)
        #expect(stream.itag == 251)
        #expect(stream.contentLength == 6_214_234)
        #expect(stream.loudnessDb == 4.5)
        #expect(stream.duration == 369.641)
        #expect(stream.bitrate == 146_460)
        #expect(!stream.isPremium)
        #expect(stream.headers == ["User-Agent": "test"], "downloads as the same client")
    }

    @Test func capsTheBitrateForLowerQualities() throws {
        let all = try response(aac, opus, opusLow)
        #expect(try stream(all, maxKbps: AudioQuality.low.maxKbps).itag == 249)
        #expect(try stream(all, maxKbps: AudioQuality.normal.maxKbps).itag == 251)
        #expect(try stream(all, maxKbps: AudioQuality.high.maxKbps).itag == 251)
        #expect(try stream(response(aac, opus), maxKbps: 64).itag == 251, "nothing within the cap, so the lowest Opus")
    }

    @Test func skipsAACAndSurroundTheEngineRefuses() throws {
        let all = try response(heAAC, aac, surround)
        #expect(try stream(all, maxKbps: 64).itag == 140)
        #expect(try stream(all).itag == 140)
    }

    @Test func fallsBackToAAC() throws {
        let stream = try stream(response(aac, video))
        #expect(stream.itag == 140)
        #expect(stream.codec == .aac)
        #expect(stream.loudnessDb == -2.5, "uses the player-wide loudness")
    }

    @Test func movesTheWebClientsLoudnessToTheUsualTarget() throws {
        let web = try JSON(data: Data("""
            {"playabilityStatus":{"status":"OK"},"streamingData":{"adaptiveFormats":[\(opus)]},
             "playerConfig":{"audioConfig":{"loudnessDb":0.5,"loudnessTargetLkfs":-7}}}
            """.utf8))
        #expect(try stream(web).loudnessDb == 11.5, "measured against -7 LKFS, so 7 dB more against -14")
        #expect(try stream(web).levelledLoudnessDb == 11.5)
    }

    @Test func levelsAWebCopyKeptBeforeTheMove() throws {
        let web = try stream(response(opus))
        let fresh = try JSONEncoder().encode(web)
        var kept = try JSONSerialization.jsonObject(with: fresh) as? [String: Any] ?? [:]
        #expect(kept["levelled"] as? Bool == true)
        kept["levelled"] = nil
        let old = try JSONDecoder().decode(ResolvedStream.self, from: JSONSerialization.data(withJSONObject: kept))
        #expect(old.levelledLoudnessDb == 11.5 && web.levelledLoudnessDb == 4.5)
        let resaved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any] ?? [:]
        #expect(resaved["levelled"] == nil, "saved again, it stays unlevelled")
        var plain = old
        plain.client = "IOS_PRODUCER"
        #expect(plain.levelledLoudnessDb == 4.5, "a plain client's measures against -14 already")
    }

    @Test func capsAACToo() throws {
        let aacHigh = #"{"itag":141,"url":"https://r1.googlevideo.com/141","mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":260000}"#
        #expect(try stream(response(aac, aacHigh), maxKbps: 192).itag == 140)
        #expect(try stream(response(aac, aacHigh)).itag == 141)
    }

    @Test func skipsDubbedTracks() throws {
        let dubbed = #"{"itag":251,"url":"https://r1.googlevideo.com/dub","mimeType":"audio/webm; codecs=\"opus\"","bitrate":160000,"audioTrack":{"audioIsDefault":false}}"#
        let original = #"{"itag":250,"url":"https://r1.googlevideo.com/250","mimeType":"audio/webm; codecs=\"opus\"","bitrate":70000,"audioTrack":{"audioIsDefault":true}}"#
        #expect(try stream(response(dubbed, original)).itag == 250)
    }

    @Test func carriesOnWithTheSameFormatOnly() throws {
        let all = try response(aac, opus, opusLow)
        let pinned = { (json: JSON, itag: Int) in try StreamResolver.stream(in: json, userAgent: "test", maxKbps: nil, itag: itag) }
        #expect(try pinned(all, 249).url.absoluteString == "https://r1.googlevideo.com/249", "not the best")
        #expect(throws: StreamResolver.noAudio, "not offered") { try pinned(all, 250) }
        #expect(throws: StreamResolver.noAudio, "scrambled") { try pinned(response(premium), 774) }
        #expect(try pinned(response(opusDrc, opus), 251).url.absoluteString == "https://r1.googlevideo.com/251", "not the compressed variant")
    }

    @Test func asksCutOffClientsLastRefusedLongestAgoFirst() {
        let names = { (cut: [String]) in StreamResolver.clients(cut: cut).map(\.name) }
        #expect(names([]) == ["VISIONOS", "IOS_PRODUCER"])
        #expect(names(["VISIONOS"]) == ["IOS_PRODUCER", "VISIONOS"])

        // Only the producer app works and was refused once before, so a download walking on from visionOS still reaches it
        var cut = ["IOS_PRODUCER"]
        #expect(StreamResolver.mark(&cut, "VISIONOS"))
        #expect(names(cut) == ["IOS_PRODUCER", "VISIONOS"])
        #expect(!StreamResolver.mark(&cut, "IOS_PRODUCER"), "already marked")
        #expect(cut == ["VISIONOS", "IOS_PRODUCER"], "but now refused last")
    }

    @Test func scrambledURLsCountAsNone() throws {
        #expect(throws: StreamResolver.noAudio) { try stream(response(premium)) }
    }

    @Test func picksScrambledPremiumFormats() throws {
        let response = try PlayerResponse(json: response(opus, premium))
        let best = try #require(bestAudio(response.formats, maxKbps: nil))
        #expect(best.itag == 774)
        #expect(best.signatureCipher != nil)
        #expect(best.url == nil)
    }

    @Test func reportsTheUnplayableReason() throws {
        let refused = try JSON(data: Data(#"{"playabilityStatus":{"status":"LOGIN_REQUIRED","reason":"Sign in to confirm your age"}}"#.utf8))
        #expect(throws: YTMError(.unavailable, "Sign in to confirm your age")) { try stream(refused) }
        #expect(throws: StreamResolver.noAudio) { try stream(response(video)) }
        #expect(throws: YTMError.self) { try PlayerResponse(json: JSON(data: Data("{}".utf8))) }
    }

    @Test func tellsLastingRefusalsFromPassingOnes() throws {
        #expect(PlayerResponse.lasting("ERROR", "Video unavailable"))
        #expect(PlayerResponse.lasting("UNPLAYABLE", "The uploader has not made this video available in your country"))
        #expect(PlayerResponse.lasting("LOGIN_REQUIRED", "This video is private"))
        #expect(!PlayerResponse.lasting("LOGIN_REQUIRED", "Sign in to confirm you’re not a bot"), "a bot check")
        #expect(!PlayerResponse.lasting("ERROR", "This content isn't available, try again later."), "throttling")
        #expect(!PlayerResponse.lasting("UNPLAYABLE", "This content isn’t available."), "throttling without a word of when")
        #expect(!PlayerResponse.lasting("UNPLAYABLE", "The following content is not available on this app."), "a client cut off")
        #expect(!PlayerResponse.lasting("LIVE_STREAM_OFFLINE", ""))

        let throttled = try JSON(data: Data(#"""
            {"playabilityStatus":{"status":"ERROR","reason":"Video unavailable",
             "errorScreen":{"playerErrorMessageRenderer":{"subreason":{"runs":[{"text":"This content isn't available, try again later."}]}}}}}
            """#.utf8))
        #expect(throws: YTMError(.unplayable, "Video unavailable"), "said in the detail") { try stream(throttled) }
    }

    /// Clients missing from `answers` get no answer, each answers after its `delays`, a long hedge so refusals must move on at once
    private func firstStream(
        _ answers: [String: JSON], delays: [String: Duration] = [:], hedgeAfter: Duration = .seconds(60), itag: Int? = nil
    ) async throws -> (ResolvedStream, failing: [String]?) {
        let start = ContinuousClock.now
        // A missed cancel or hedge would wait out a delay or the hedge
        defer { #expect(start.duration(to: .now) < .seconds(5)) }
        return try await StreamResolver.firstStream(of: ClientProfile.plainStreamClients, maxKbps: nil, itag: itag, hedgeAfter: hedgeAfter) { client in
            if let delay = delays[client.name] { try await Task.sleep(for: delay) }
            guard let json = answers[client.name] else { throw YTMError(.network, "No connection.") }
            return json
        }
    }

    @Test func onlyAFailedRequestCountsAgainstAClient() async throws {
        let refused = try JSON(data: Data(#"{"playabilityStatus":{"status":"ERROR","reason":"Video unavailable"}}"#.utf8))
        let playable = try response(opus)
        let (stream, failing) = try await firstStream(["VISIONOS": refused, "IOS_PRODUCER": playable])
        #expect(stream.client == "IOS_PRODUCER" && failing == [], "a refusal is an answer")
        #expect(try await firstStream(["IOS_PRODUCER": playable]).failing == ["VISIONOS"], "no answer counts")
        #expect(try await firstStream(["IOS_PRODUCER": playable], itag: 251).failing == ["VISIONOS"], "pinned to a format too")
        #expect(try await firstStream(["VISIONOS": playable]).failing == nil, "the first asked played")
        await #expect(throws: YTMError(.unavailable, "Video unavailable"), "every client refusing still lasts") {
            try await firstStream(["VISIONOS": refused, "IOS_PRODUCER": refused])
        }
    }

    @Test func asksTheNextClientWhenOneStaysSilent() async throws {
        let playable = try response(opus)
        let refused = try JSON(data: Data(#"{"playabilityStatus":{"status":"ERROR","reason":"Video unavailable"}}"#.utf8))
        let both = ["VISIONOS": playable, "IOS_PRODUCER": playable]
        let (stream, failing) = try await firstStream(both, delays: ["VISIONOS": .seconds(60)], hedgeAfter: .milliseconds(20))
        #expect(stream.client == "IOS_PRODUCER" && failing == ["VISIONOS"], "the silent one is cancelled and counts against it")

        let (first, unanswered) = try await firstStream(["VISIONOS": playable], delays: ["VISIONOS": .milliseconds(50)], hedgeAfter: .milliseconds(10))
        #expect(first.client == "VISIONOS" && unanswered == ["IOS_PRODUCER"], "a late first answer still wins")
        let pending = try await firstStream(both, delays: ["VISIONOS": .milliseconds(50), "IOS_PRODUCER": .seconds(60)], hedgeAfter: .milliseconds(10))
        #expect(pending.failing == nil, "one still asking when the first answers isn't held against it")

        let privateVideo = try JSON(data: Data(#"{"playabilityStatus":{"status":"LOGIN_REQUIRED","reason":"This video is private"}}"#.utf8))
        await #expect(throws: YTMError(.unavailable, "This video is private"), "errors keep client order") {
            try await firstStream(["VISIONOS": privateVideo, "IOS_PRODUCER": refused], delays: ["VISIONOS": .milliseconds(50)], hedgeAfter: .milliseconds(10))
        }
    }

    @Test func aRefusalLastsOnlyIfEveryClientsDoes() {
        let gone = YTMError(.unavailable, "Video unavailable")
        let offline = YTMError(.network, "No connection.")
        #expect(StreamResolver.failure([gone, gone]) as? YTMError == gone)
        #expect(StreamResolver.failure([gone, offline]) as? YTMError == YTMError(.unplayable, "Video unavailable"))
        #expect(StreamResolver.failure([offline, gone]) as? YTMError == YTMError(.unplayable, "Video unavailable"), "an answer over a timeout")
        #expect(StreamResolver.failure([offline, offline]) as? YTMError == offline)
        #expect(StreamResolver.failure([]) as? YTMError == StreamResolver.noAudio)
    }

    @Test func aFreshVisitorIsTriedOnlyForAnAnswerThatMayChange() {
        let gone = YTMError(.unavailable, "Video unavailable")
        let offline = YTMError(.network, "No connection.")
        #expect(!StreamResolver.freshVisitorMayHelp(StreamResolver.failure([gone, gone])))
        #expect(StreamResolver.freshVisitorMayHelp(StreamResolver.failure([gone, offline])))
        #expect(!StreamResolver.freshVisitorMayHelp(StreamResolver.failure([offline, offline])))
    }

    @Test func blocksStreamsOffTheAllowlist() throws {
        let elsewhere = #"{"itag":251,"url":"https://example.com/251","mimeType":"audio/webm; codecs=\"opus\"","bitrate":146460}"#
        #expect(throws: StreamResolver.noAudio) { try stream(response(elsewhere)) }
    }

    @Test func fieldMasksIncludeEveryReadField() {
        func balanced(_ mask: String) -> Bool {
            var depth = 0
            for character in mask {
                if character == "(" {
                    depth += 1
                } else if character == ")" {
                    depth -= 1
                    if depth < 0 { return false }
                }
            }
            return depth == 0
        }

        let plain = PlayerResponse.fieldMask
        let premium = PlayerResponse.premiumFieldMask
        let tracking = PlayReport.fieldMask
        #expect(balanced(plain))
        #expect(balanced(premium))
        #expect(balanced(tracking))
        for field in [
            "status",
            "reason",
            "errorScreen.playerErrorMessageRenderer.subreason",
            "serverAbrStreamingUrl",
            "itag",
            "url",
            "signatureCipher",
            "bitrate",
            "mimeType",
            "contentLength",
            "approxDurationMs",
            "loudnessDb",
            "isDrc",
            "audioChannels",
            "audioTrack",
            "lastModified",
            "xtags",
            "loudnessTargetLkfs",
            "videoPlaybackUstreamerConfig",
        ] {
            #expect(plain.contains(field))
        }
        #expect(!plain.contains("playbackTracking"))
        #expect(!plain.contains("serviceTrackingParams"))
        #expect(premium == plain + "," + tracking)
        for field in [
            "videostatsPlaybackUrl.baseUrl",
            "videostatsWatchtimeUrl.baseUrl",
            "videostatsScheduledFlushWalltimeSeconds",
            "videostatsDefaultFlushIntervalSeconds",
            "responseContext.serviceTrackingParams",
        ] {
            #expect(tracking.contains(field))
        }
    }
}
