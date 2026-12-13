import Foundation

/// ytmcheck's probes cut down to run on the phone, each answered in plain words
public enum SelfTest: Hashable, Sendable {
    case network
    /// A plain URL stream client by its InnerTube name
    case client(String)
    case premiumPlayer
    case lyricsHub

    /// In the order shown
    public static let all: [SelfTest] =
        [.network] + ClientProfile.plainStreamClients.map { SelfTest.client($0.name) } + [.premiumPlayer, .lyricsHub]

    public var title: String {
        switch self {
        case .network: String(localized: "Network")
        case .client(let name): String(localized: "Stream client \(name)")
        case .premiumPlayer: String(localized: "Premium player")
        case .lyricsHub: String(localized: "Better Lyrics' hub")
        }
    }

    public struct Outcome: Sendable {
        public let passed: Bool
        public let words: String
        /// Untranslated, for whoever reads a shared report, never a URL or token
        public let detail: String
    }

    /// Long standing, a song not a video, with lyrics
    static let song = Track(id: "J7p4bzqLvCw", title: "Blinding Lights", artists: [ArtistRef(id: nil, name: "The Weeknd")], duration: 202)
    /// Fetched at the start and past the first megabyte, where googlevideo cuts some networks off
    static let probeLength: Int64 = 16 << 10
    static let cutOffPoint: Int64 = 1 << 20

    /// A YTMError's own sentence, anything else only by its type as a system error's text may hold its URL
    static func failure(_ error: any Error) -> Outcome {
        guard let error = error as? YTMError else {
            return Outcome(passed: false, words: String(localized: "It failed."), detail: String(describing: type(of: error)))
        }
        return Outcome(passed: false, words: error.message, detail: error.kind.rawValue + (error.status.map { " \($0)" } ?? ""))
    }
}

extension YTMusic {
    /// Signed out, and never changes which clients songs ask first
    @concurrent
    public func selfTest(_ test: SelfTest) async -> SelfTest.Outcome {
        let clock = ContinuousClock()
        let started = clock.now
        let outcome: SelfTest.Outcome
        do {
            outcome = switch test {
            case .network: try await pingYouTube()
            case .client(let name): try await probeClient(name)
            case .premiumPlayer: try await checkPlayer()
            case .lyricsHub: await askHub()
            }
        } catch {
            outcome = SelfTest.failure(error)
        }
        let took = Int((clock.now - started) / .milliseconds(1))
        return SelfTest.Outcome(passed: outcome.passed, words: outcome.words, detail: "\(outcome.detail), \(took) ms")
    }

    private func pingYouTube() async throws -> SelfTest.Outcome {
        guard let url = URL(string: "https://www.youtube.com/generate_204") else { throw YTMError.blocked }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        let (_, response) = try await HTTP.data(for: request)
        let via = switch Proxy.inUse {
        case .system: ""
        case .direct: ", direct"
        case .custom: ", proxy"
        }
        let detail = "\(response.statusCode)" + via
        return SelfTest.Outcome(passed: true, words: String(localized: "Reached YouTube."), detail: detail)
    }

    private func probeClient(_ name: String) async throws -> SelfTest.Outcome {
        guard let client = ClientProfile.plainStreamClients.first(where: { $0.name == name }) else { throw StreamResolver.noAudio }
        let stream = try await StreamResolver(innerTube: innerTube, store: store).resolve(videoId: SelfTest.song.id, as: client, maxKbps: nil)
        async let start: Void = Self.fetch(stream, from: 0)
        async let deep = Self.fetchPastCutOff(stream)
        let (_, reachedDeep) = try await (start, deep)
        return SelfTest.Outcome(
            passed: true, words: String(localized: "Gave a stream that downloads."),
            detail: "itag \(stream.itag) \(stream.badge)" + (stream.contentLength > 0 ? ", \(stream.contentLength >> 10) KB" : "")
                + (reachedDeep ? ", past 1 MB" : "")
        )
    }

    /// Whether the file was long enough to fetch past where googlevideo cuts clients off
    static func fetchPastCutOff(_ stream: ResolvedStream) async throws -> Bool {
        guard stream.contentLength >= SelfTest.cutOffPoint + SelfTest.probeLength else { return false }
        try await fetch(stream, from: SelfTest.cutOffPoint)
        return true
    }

    /// A URL can resolve and still be refused, so a few bytes are fetched as the player would
    private static func fetch(_ stream: ResolvedStream, from start: Int64) async throws {
        let length = stream.contentLength
        let end = length > 0 ? min(start + SelfTest.probeLength, length) : start + SelfTest.probeLength
        var request = URLRequest(url: stream.url)
        for (name, value) in stream.headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("bytes=\(start)-\(end - 1)", forHTTPHeaderField: "Range")
        let (data, response) = try await HTTP.data(for: request)
        let count = Int64(data.count)
        // Without a length the stream may end inside the probe
        guard response.statusCode == 206, length > 0 ? count == end - start : (1...end - start).contains(count) else {
            throw YTMError(.unplayable, String(localized: "YouTube stopped sending the stream."), status: response.statusCode)
        }
    }

    /// YouTube's current player, not the one held, as that may be what broke
    private func checkPlayer() async throws -> SelfTest.Outcome {
        let player = try await PlayerScript.load(store: store)
        guard try await player.unscrambles() else { throw PlayerScript.wrongAnswer }
        return SelfTest.Outcome(
            passed: true, words: String(localized: "Unscrambles YouTube's streams, as Premium needs."),
            detail: "player \(player.id), sts \(player.signatureTimestamp)"
        )
    }

    private func askHub() async -> SelfTest.Outcome {
        if ThirdParty.shared.isHeld(LyricsHub.host) {
            let words = String(localized: "The hub asked Lily to wait a while, so lyrics come from the other sites meanwhile.")
            return SelfTest.Outcome(passed: false, words: words, detail: "held")
        }
        // Past the check's own 20 s limit and the pass's exchange
        guard await HubPass.shared.pass(within: .seconds(30)) != nil else {
            let words = String(localized: "Cloudflare's check for the hub hasn't passed lately, so lyrics come from the other sites meanwhile.")
            return SelfTest.Outcome(passed: false, words: words, detail: "no pass")
        }
        // Bounded, so a stalled answer doesn't hold the report
        let found = await LyricsSite.within(.seconds(10)) { await LyricsHub.lyrics(for: SelfTest.song) }
        guard let found, !found.byProvider.isEmpty else {
            let words = String(localized: "The hub didn't answer, so lyrics come from the other sites meanwhile.")
            let answered = found?.answered.sorted().joined(separator: " ") ?? ""
            let detail = answered.isEmpty ? "no answer" : "no lyrics from \(answered)"
            return SelfTest.Outcome(passed: false, words: words, detail: detail)
        }
        return SelfTest.Outcome(passed: true, words: String(localized: "Answers with lyrics."), detail: found.byProvider.keys.sorted().joined(separator: " "))
    }
}
