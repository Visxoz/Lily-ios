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
    private let heAACv2 = #"{"itag":139,"url":"https://r1.googlevideo.com/139v2","mimeType":"audio/mp4; codecs=\"mp4a.40.29\"","bitrate":32000}"#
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

    @Test func usesHEAACForLowQualityAndSkipsUnsupportedCodecsAndSurround() throws {
        let all = try response(heAAC, aac, surround)
        let low = try stream(all, maxKbps: AudioQuality.low.maxKbps)
        #expect(low.itag == 139 && low.codec == .aac, "HE-AAC itag 139 picked for low quality")
        #expect(try stream(all).itag == 140, "higher bitrate AAC-LC wins without a cap, surround skipped")
        #expect(try stream(response(heAACv2, aac), maxKbps: 64).itag == 140, "mp4a.40.29 stays excluded")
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
        let dubbedOmittedDefault = #"{"itag":251,"url":"https://r1.googlevideo.com/dub2","mimeType":"audio/webm; codecs=\"opus\"","bitrate":165000,"audioTrack":{"id":"es.4"}}"#
        let original = #"{"itag":250,"url":"https://r1.googlevideo.com/250","mimeType":"audio/webm; codecs=\"opus\"","bitrate":70000,"audioTrack":{"audioIsDefault":true}}"#
        #expect(try stream(response(dubbed, dubbedOmittedDefault, original)).itag == 250)
    }

    /// The wire form, base64url protobuf of repeated `{1, key, 2, value}` pairs
    private func xtags(_ pairs: [(String, String)]) -> String {
        var wire = Data()
        for (key, value) in pairs {
            let pair: Data = Protobuf.field(1, Data(key.utf8)) + Protobuf.field(2, Data(value.utf8))
            wire += Protobuf.field(1, pair)
        }
        return wire.base64URLEncodedString()
    }

    private func track(_ name: String, isDefault: Bool, tags: String) -> String {
        #"{"itag":251,"url":"https://r1.googlevideo.com/\#(name)","mimeType":"audio/webm; codecs=\"opus\"","bitrate":140000,"audioTrack":{"audioIsDefault":\#(isDefault)},"xtags":"\#(tags)"}"#
    }

    @Test func prefersTheOriginalTrackOverADefaultDub() throws {
        let dub = xtags([("acont", "dubbed-auto"), ("lang", "es")])
        for tags in [xtags([("lang", "en"), ("acont", "original")]), "acont=original", "lang=en:acont=original"] {
            let all = try response(track("dub", isDefault: true, tags: dub), track("orig", isDefault: false, tags: tags))
            #expect(try stream(all).url.absoluteString == "https://r1.googlevideo.com/orig")
            let pinned = try StreamResolver.stream(in: all, userAgent: "test", maxKbps: nil, itag: 251)
            #expect(pinned.url.absoluteString == "https://r1.googlevideo.com/orig", "carries on with the same track")
        }
    }

    @Test func readsTagsAsYouTubeSendsThem() throws {
        // YouTube's own tag for a compressed variant, field 1 holding drc = 1
        #expect(xtags([("drc", "1")]) == "CggKA2RyYxIBMQ")
        let json = try JSON(data: Data(track("drc", isDefault: true, tags: "CggKA2RyYxIBMQ").utf8))
        let drc = try #require(Format(json: json))
        #expect(!drc.isOriginal)
    }

    @Test func fallsBackToTheDefaultTrackWithoutAnOriginalTag() throws {
        for junk in ["", "%%%", "AAAA", "CgA", "acont=originally", "_-_-"] {
            let all = try response(track("other", isDefault: false, tags: junk), track("def", isDefault: true, tags: junk))
            #expect(try stream(all).url.absoluteString == "https://r1.googlevideo.com/def", "\(junk)")
        }
        #expect(try stream(response(aac, opus)).itag == 251, "untracked formats still play")

        // An original nobody can fetch doesn't knock out the default
        let scrambled = #"{"itag":251,"signatureCipher":"s=a","mimeType":"audio/webm; codecs=\"opus\"","bitrate":140000,"audioTrack":{"audioIsDefault":false},"xtags":"acont=original"}"#
        let formats = try PlayerResponse(json: response(track("def", isDefault: true, tags: ""), scrambled)).formats
        #expect(sameFormat(formats, itag: 251) { $0.url != nil }?.url == "https://r1.googlevideo.com/def")
        let bare = scrambled.replacingOccurrences(of: #""signatureCipher":"s=a","#, with: "")
        #expect(try stream(response(track("def", isDefault: true, tags: ""), bare)).url.absoluteString == "https://r1.googlevideo.com/def")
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
        #expect(names([]) == ["VISIONOS", "VISIONOS 0.1", "IOS_PRODUCER"])
        #expect(names(["VISIONOS"]) == ["VISIONOS 0.1", "IOS_PRODUCER", "VISIONOS"])

        // Only the producer app works and was refused once before, so a download walking on from visionOS still reaches it
        var cut = ["IOS_PRODUCER"]
        #expect(StreamResolver.mark(&cut, "VISIONOS"))
        #expect(names(cut) == ["VISIONOS 0.1", "IOS_PRODUCER", "VISIONOS"])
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
        try await firstStream(hedgeAfter: hedgeAfter, itag: itag) { client in
            if let delay = delays[client.name] { try await Task.sleep(for: delay) }
            guard let json = answers[client.name] else { throw YTMError(.network, "No connection.") }
            return json
        }
    }

    private func firstStream(
        hedgeAfter: Duration, itag: Int? = nil, ask: @escaping @Sendable (ClientProfile) async throws -> JSON
    ) async throws -> (ResolvedStream, failing: [String]?) {
        let start = ContinuousClock.now
        // A missed cancel or hedge would wait out a delay or the hedge
        defer { #expect(start.duration(to: .now) < .seconds(5)) }
        return try await StreamResolver.firstStream(of: [.visionOS, .iOSProducer], maxKbps: nil, itag: itag, hedgeAfter: hedgeAfter, ask: ask)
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

        // Answers only once the next client is asked, however late a busy runner fires the hedge
        let hedged = AsyncStream<Void>.makeStream()
        let (first, unanswered) = try await firstStream(hedgeAfter: .milliseconds(10)) { client in
            guard client.name == "VISIONOS" else {
                hedged.continuation.yield()
                throw YTMError(.network, "No connection.")
            }
            for await _ in hedged.stream { break }
            // Lets the next client's failure land first
            try await Task.sleep(for: .milliseconds(50))
            return playable
        }
        #expect(first.client == "VISIONOS" && unanswered == ["IOS_PRODUCER"], "a late first answer still wins")

        let pendingHedged = AsyncStream<Void>.makeStream()
        let pending = try await firstStream(hedgeAfter: .milliseconds(10)) { client in
            guard client.name == "VISIONOS" else {
                pendingHedged.continuation.yield()
                try await Task.sleep(for: .seconds(60))
                return playable
            }
            for await _ in pendingHedged.stream { break }
            return playable
        }
        #expect(pending.failing == nil, "one still asking when the first answers isn't held against it")

        let privateVideo = try JSON(data: Data(#"{"playabilityStatus":{"status":"LOGIN_REQUIRED","reason":"This video is private"}}"#.utf8))
        let orderHedged = AsyncStream<Void>.makeStream()
        await #expect(throws: YTMError(.unavailable, "This video is private"), "errors keep client order") {
            try await firstStream(hedgeAfter: .milliseconds(10)) { client in
                guard client.name == "VISIONOS" else {
                    orderHedged.continuation.yield()
                    return refused
                }
                for await _ in orderHedged.stream { break }
                // Lets the second client's refusal land before the first answers
                try await Task.sleep(for: .milliseconds(50))
                return privateVideo
            }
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

    @Test func aClientTurnedAwaySaysNothingOfTheSong() {
        let turnedAway = YTMError(status: 400)
        let gone = YTMError(.unavailable, "Video unavailable")
        let botCheck = YTMError(.unplayable, "Sign in")
        let offline = YTMError(.network, "No connection.")
        let failure = { (errors: [YTMError]) in StreamResolver.failure(StreamResolver.aboutTheSong(errors)) as? YTMError }
        #expect(failure([gone, turnedAway]) == gone && failure([turnedAway, gone]) == gone, "the rest still agree")
        #expect(failure([turnedAway, botCheck]) == botCheck, "nor hides another's answer")
        #expect(failure([turnedAway, gone, offline]) == YTMError(.unplayable, "Video unavailable"))
        #expect(failure([turnedAway, offline]) == turnedAway && failure([turnedAway]) == turnedAway)
        #expect(StreamResolver.freshVisitorMayHelp(turnedAway), "a fresh visitor ID may not be turned away")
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

        let plain = PlayerResponse.plainFieldMask
        let sabr = PlayerResponse.sabrFieldMask
        let premiumFormat = PlayerResponse.premiumFormatMask
        let premium = PlayerResponse.premiumFieldMask
        let loudness = PlayerResponse.loudnessFieldMask
        let tracking = PlayReport.fieldMask
        for mask in [plain, sabr, premiumFormat, premium, loudness, tracking] {
            #expect(balanced(mask))
        }
        let shared = [
            "status",
            "reason",
            "errorScreen.playerErrorMessageRenderer.subreason(simpleText,runs.text)",
            "itag",
            "url",
            "bitrate",
            "mimeType",
            "contentLength",
            "approxDurationMs",
            "loudnessDb",
            "isDrc",
            "audioChannels",
            "audioTrack(audioIsDefault,id),xtags",
            "loudnessTargetLkfs",
        ]
        for field in shared {
            #expect(plain.contains(field))
            #expect(sabr.contains(field))
            #expect(premium.contains(field))
        }
        for omittedFromPlain in ["serverAbrStreamingUrl", "signatureCipher", "videoPlaybackUstreamerConfig", "lastModified", "playbackTracking", "serviceTrackingParams"] {
            #expect(!plain.contains(omittedFromPlain))
        }
        for sabrField in ["serverAbrStreamingUrl", "signatureCipher", "lastModified", "xtags", "videoPlaybackUstreamerConfig"] {
            #expect(sabr.contains(sabrField))
        }
        #expect(!sabr.contains("playbackTracking"))
        #expect(!sabr.contains("serviceTrackingParams"))
        #expect(premium.contains("signatureCipher"))
        for omittedFromPremium in ["serverAbrStreamingUrl", "videoPlaybackUstreamerConfig", "lastModified"] {
            #expect(!premium.contains(omittedFromPremium))
        }
        #expect(premium == premiumFormat + "," + tracking)
        #expect(loudness == "playerConfig.audioConfig(loudnessDb,loudnessTargetLkfs)")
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

    @Test func poTokenInterpreterDiskCacheReusesAndCapsAtFourFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "potokens-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try (0..<6).map { try #require(URL(string: "https://www.google.com/js/th/hash\($0).js")) }
        for (index, url) in urls.prefix(4).enumerated() {
            POTokens.cacheInterpreter("script-\(index)", for: url, in: directory)
            // Space mtimes clearly so eviction order is deterministic
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for file in files where (try? String(contentsOf: file, encoding: .utf8)) == "script-\(index)" {
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1_000 + index * 10))], ofItemAtPath: file.path(percentEncoded: false))
            }
        }
        // Reading url[0] touches its mtime so url[1] becomes oldest
        #expect(POTokens.cachedInterpreter(for: urls[0], in: directory) == "script-0")
        POTokens.cacheInterpreter("script-4", for: urls[4], in: directory)
        #expect(POTokens.cachedInterpreter(for: urls[0], in: directory) == "script-0", "touched entry kept")
        #expect(POTokens.cachedInterpreter(for: urls[1], in: directory) == nil, "oldest untouched entry evicted")
        #expect(POTokens.cachedInterpreter(for: urls[4], in: directory) == "script-4")
        let kept = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "js" }
        #expect(kept.count == POTokens.maxCachedInterpreters)
    }

    @Test func poTokenSnapshotCachesFreshScriptOnlyOnSuccessAndEvictsPoisonedDiskCopy() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "potokens-validate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try #require(URL(string: "https://www.google.com/js/th/fresh12345678901234567890.js"))

        // Fresh network script failing snapshot must not be persisted
        await #expect(throws: BotGuardFailure.vm) {
            _ = try await POTokens.validatedSnapshot(script: "bad-js", url: url, source: .network, in: directory) {
                throw BotGuardFailure.vm
            }
        }
        #expect(POTokens.cachedInterpreter(for: url, in: directory) == nil)

        // Fresh network script succeeding snapshot is persisted
        let attestation = try await POTokens.validatedSnapshot(script: "good-js", url: url, source: .network, in: directory) {
            "ok-attestation"
        }
        #expect(attestation == "ok-attestation")
        #expect(POTokens.cachedInterpreter(for: url, in: directory) == "good-js")

        // Cancellation does not evict a healthy disk copy
        await #expect(throws: CancellationError.self) {
            _ = try await POTokens.validatedSnapshot(script: "good-js", url: url, source: .disk, in: directory) {
                throw CancellationError()
            }
        }
        #expect(POTokens.cachedInterpreter(for: url, in: directory) == "good-js")

        // A disk-loaded script failing snapshot is evicted from disk
        await #expect(throws: BotGuardFailure.vm) {
            _ = try await POTokens.validatedSnapshot(script: "good-js", url: url, source: .disk, in: directory) {
                throw BotGuardFailure.vm
            }
        }
        #expect(POTokens.cachedInterpreter(for: url, in: directory) == nil, "poisoned cached script removed")
    }
}
