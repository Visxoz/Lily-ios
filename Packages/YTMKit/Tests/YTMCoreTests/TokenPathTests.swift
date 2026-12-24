import Foundation
import Testing
@testable import YTMCore

@Suite struct TokenPathTests {
    private let openClients = [ClientProfile.visionOS, .olderVisionOS]
    private let laterClients = [ClientProfile.iOSProducer]

    private func stream(_ name: String) throws -> ResolvedStream {
        let url = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?from=\(name)"))
        return ResolvedStream(url: url, headers: [:], itag: 251, codec: .opus, contentLength: 1, bitrate: 1, duration: nil, loudnessDb: nil)
    }

    /// The stages asked in order, each answering with its result, and what the whole gave
    private func stages(
        open: Result<Void, any Error> = .success(()), token: Result<Void, any Error> = .success(()),
        later: Result<Void, any Error> = .success(()), opening: [ClientProfile]? = nil
    ) async throws -> (asked: [String], result: Result<String, any Error>) {
        var asked: [String] = []
        func answer(_ stage: String, _ result: Result<Void, any Error>) throws -> ResolvedStream {
            asked.append(stage)
            try result.get()
            return try stream(stage)
        }
        let result: Result<String, any Error>
        do {
            let won = try await StreamResolver.inStages(
                open: opening ?? openClients, later: laterClients,
                asking: { clients in
                    switch clients.map(\.name) {
                    case openClients.map(\.name): try answer("open", open)
                    case laterClients.map(\.name): try answer("later", later)
                    case let names: try answer(names.joined(separator: "+"), .success(()))
                    }
                },
                token: { try answer("token", token) }
            )
            result = .success(won.url.query() ?? "")
        } catch {
            result = .failure(error)
        }
        return (asked, result)
    }

    private let refused = YTMError(.unplayable, "refused")
    private let offline = YTMError(.network, "offline")
    private let gone = YTMError(.unavailable, "gone")

    @Test func asksTheOpenClientsFirst() async throws {
        let (asked, result) = try await stages()
        #expect(asked == ["open"] && (try? result.get()) == "from=open")
    }

    @Test func asksTheAACClientAfterTheTokenPathAndCutOffOnesLast() {
        let split = { (cut: [String]) in
            let (open, later) = StreamResolver.split(StreamResolver.clients(cut: cut), cut: cut)
            return [open.map(\.name), later.map(\.name)]
        }
        #expect(split([]) == [["VISIONOS", "VISIONOS 0.1"], ["IOS_PRODUCER"]])
        #expect(split(["VISIONOS"]) == [["VISIONOS 0.1"], ["IOS_PRODUCER", "VISIONOS"]], "each version is cut off on its own")
        #expect(split(["VISIONOS", "VISIONOS 0.1"]) == [[], ["IOS_PRODUCER", "VISIONOS", "VISIONOS 0.1"]])
        #expect(split(["IOS_PRODUCER"]) == [["VISIONOS", "VISIONOS 0.1"], ["IOS_PRODUCER"]])
    }

    @Test func triesTheTokenPathBeforeLaterClients() async throws {
        let (asked, result) = try await stages(open: .failure(refused))
        #expect(asked == ["open", "token"] && (try? result.get()) == "from=token")
        let (all, last) = try await stages(open: .failure(refused), token: .failure(refused))
        #expect(all == ["open", "token", "later"] && (try? last.get()) == "from=later")
    }

    @Test func startsWithTheTokenPathWhenEveryClientIsCutOff() async throws {
        let (asked, result) = try await stages(token: .failure(refused), opening: [])
        #expect(asked == ["token", "later"] && (try? result.get()) == "from=later")
    }

    @Test func asksTheTokenPathEvenAfterARefusal() async throws {
        let (asked, result) = try await stages(open: .failure(gone))
        #expect(asked == ["open", "token"] && (try? result.get()) == "from=token")
        let (all, last) = try await stages(open: .failure(gone), token: .failure(gone), later: .failure(gone))
        #expect(all == ["open", "token", "later"])
        #expect(throws: gone, "every path refusing still lasts") { try last.get() }
    }

    @Test func failsAtOnceWithNoConnection() async throws {
        let (asked, result) = try await stages(open: .failure(offline))
        #expect(asked == ["open"])
        #expect(throws: offline) { try result.get() }
    }

    @Test func goesOnToLaterClientsWhenTheTokenPathHasNoConnection() async throws {
        let (asked, result) = try await stages(open: .failure(refused), token: .failure(offline))
        #expect(asked == ["open", "token", "later"] && (try? result.get()) == "from=later")
    }

    @Test func hidesTheTokenPathsOwnFailures() async throws {
        let (asked, result) = try await stages(token: .failure(URLError(.badServerResponse)), later: .failure(offline), opening: [])
        #expect(asked == ["token", "later"])
        #expect(throws: StreamResolver.noAudio, "an answer beats a failed connection") { try result.get() }
    }

    @Test func internalTokenFailureDoesNotDowngradeUnanimousUnavailable() async throws {
        let (askedBotGuard, botGuard) = try await stages(open: .failure(gone), token: .failure(BotGuardFailure.vm), later: .failure(gone))
        #expect(askedBotGuard == ["open", "token", "later"])
        #expect(throws: gone, "local BotGuard failure keeps unanimous unavailable so visitor ID is not refetched") { try botGuard.get() }

        let (_, unprepared) = try await stages(open: .failure(gone), token: .failure(YTMError.playerUnprepared), later: .failure(gone))
        #expect(throws: gone) { try unprepared.get() }

        let (_, transient) = try await stages(open: .failure(gone), token: .failure(refused), later: .failure(gone))
        #expect(throws: YTMError(.unplayable, "gone"), "a transient answer from YouTube still retries with a fresh visitor") { try transient.get() }
    }

    @Test func passesOnCancellation() async throws {
        let (fromOpen, opened) = try await stages(open: .failure(CancellationError()))
        #expect(fromOpen == ["open"])
        #expect(throws: CancellationError.self) { try opened.get() }
        let (fromToken, tokened) = try await stages(open: .failure(refused), token: .failure(CancellationError()))
        #expect(fromToken == ["open", "token"])
        #expect(throws: CancellationError.self) { try tokened.get() }
        let (fromLater, lastly) = try await stages(open: .failure(refused), token: .failure(refused), later: .failure(CancellationError()))
        #expect(fromLater == ["open", "token", "later"])
        #expect(throws: CancellationError.self) { try lastly.get() }
    }

    @Test func addsTheTokenKeepingTheSignedQueryAsItIs() throws {
        let signed = "https://rr1.googlevideo.com/videoplayback?sig=AB%2FCD%3D%3D&sparams=a%2Cb&n=x"
        let url = try TokenStreams.adding("Mn-_=+/", to: try #require(URL(string: signed)))
        #expect(url.absoluteString == signed + "&pot=Mn-_%3D%2B%2F")
        let bare = try TokenStreams.adding("t", to: try #require(URL(string: "https://rr1.googlevideo.com/videoplayback")))
        #expect(bare.absoluteString == "https://rr1.googlevideo.com/videoplayback?pot=t")
        #expect(throws: StreamResolver.noAudio, "off the allowlist") {
            try TokenStreams.adding("t", to: try #require(URL(string: "https://evil.example/videoplayback")))
        }
    }

    @Test func plainStreamSkipsCipheredHigherBitrateFormatForPlainURL() throws {
        let json = JSON([
            "playabilityStatus": ["status": "OK"],
            "streamingData": [
                "adaptiveFormats": [
                    [
                        "itag": 774,
                        "signatureCipher": "s=abc&sp=sig&url=https%3A%2F%2Frr1.googlevideo.com%2Fvideoplayback%3Fitag%3D774",
                        "mimeType": #"audio/webm; codecs="opus""#,
                        "bitrate": 260_000,
                    ],
                    [
                        "itag": 251,
                        "url": "https://rr1.googlevideo.com/videoplayback?itag=251",
                        "mimeType": #"audio/webm; codecs="opus""#,
                        "bitrate": 140_000,
                    ],
                ],
            ],
        ] as [String: Any])
        let resolved = try StreamResolver.stream(in: json, userAgent: "test", maxKbps: nil)
        #expect(resolved.itag == 251)
    }
}
