import Foundation
import Synchronization

/// Better Lyrics' hub: Apple Music's, Spicy Lyrics', lrc.red's, QQ Music's, KuGou's and LRCLIB's lyrics in one
/// answer, behind a day's pass got only by passing Cloudflare's check in a browser, which the app runs.
public enum LyricsHub {
    public static let host = "lyrics.api.dacubeking.com"

    /// How a run of Cloudflare's check went.
    public enum Check: Equatable, Sendable {
        case passed(token: String)
        case failed
        /// It couldn't run then, as with the app in the background, so it runs again with the next song.
        case skipped
    }

    public static func useCheck(_ check: @escaping @Sendable () async -> Check) {
        HubPass.shared.use(check)
    }

    struct Found: Equatable {
        /// Apple Music's lyrics and those like them, best first.
        var apple: [Lyrics] = []
        var others: [Lyrics] = []
        /// Sites already answered, lyrics or none, so not asked again, asksLrcRedNow drops binimum unless lrc.red searches alike
        var answered: Set<String> = []
        /// Each site's lyrics by the hub's name for it
        var byProvider: [String: Lyrics] = [:]
    }

    /// Nil without a pass after a short wait for one on its way, or on failure, `providers` read until they answer
    static func lyrics(
        for track: Track, awaiting providers: Set<String>? = nil,
        ignoring ignored: Set<String> = []
    ) async -> Found? {
        guard let jwt = await HubPass.shared.pass(within: passWait), let url = URL(string: "https://\(host)/v2/lyrics") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = LyricsSite.query([
            "videoId": track.id, "song": track.title, "artist": track.artistNames, "duration": track.duration.map(String.init), "token": jwt,
        ]).map { Data($0.utf8) }
        // A song loading while fetched ahead shares one answer
        let key = Read(body: request.httpBody, providers: providers, ignored: ignored)
        return try? await reads.value(for: key) { [request] in
            await read(request, jwt: jwt, awaiting: providers, ignoring: ignored)
        }
    }

    private struct Read: Hashable, Sendable {
        let body: Data?
        let providers: Set<String>?
        let ignored: Set<String>
    }

    private static let reads = Joined<Read, Found?>()
    /// How long a song waits on a check under way, as the other sites' lyrics wait on the hub's
    private static let passWait = Duration.seconds(5)

    private static func read(
        _ request: URLRequest, jwt: String, awaiting providers: Set<String>?,
        ignoring ignored: Set<String>
    ) async -> Found? {
        var prepared = request
        prepared.timeoutInterval = 4
        prepared.setValue("Lily", forHTTPHeaderField: "User-Agent")
        let chunks: AsyncThrowingStream<Data, any Error>
        do {
            chunks = try await ThirdParty.shared.chunks(for: prepared)
        } catch let error as YTMError where error.status == 404 {
            return nil
        } catch let error as YTMError where error.status == 403 {
            await HubPass.shared.refused(jwt)
            return nil
        } catch {
            return nil
        }
        return await found(streamingChunks: chunks, awaiting: providers, ignoring: ignored)
    }

    /// Each site's data event as chunks arrive, ending early once nothing still to come can beat what has
    static func found<Chunks: AsyncSequence>(
        streamingChunks chunks: Chunks, awaiting providers: Set<String>? = nil,
        ignoring ignored: Set<String> = []
    ) async -> Found where Chunks.Element == Data {
        var events = Events()
        events.ignored = ignored
        var event: [UInt8] = []
        event.reserveCapacity(4096)
        do {
            for try await chunk in chunks {
                if events.feed(chunk, buffer: &event, awaiting: providers) { return events.found }
            }
            events.read(bytes: event)
        } catch {
            // What came is kept, as each site's lyrics are whole in its own event
        }
        return events.found
    }

    /// Each site's data event as it comes, not once the slowest answers, read until nothing still to come could be
    /// chosen over what has, on a stall or failure what came before it
    static func found<Bytes: AsyncSequence>(
        streaming bytes: Bytes, awaiting providers: Set<String>? = nil,
        ignoring ignored: Set<String> = []
    ) async -> Found where Bytes.Element == UInt8 {
        var events = Events()
        events.ignored = ignored
        var event: [UInt8] = []
        do {
            for try await byte in bytes {
                if events.feed(CollectionOfOne(byte), buffer: &event, awaiting: providers) { return events.found }
            }
            events.read(bytes: event)
        } catch {
            // What came is kept, as each site's lyrics are whole in its own event
        }
        return events.found
    }

    /// The events read so far, by site.
    struct Events {
        /// Apple Music's kind, best first, then the others.
        private static let apple = ["golyrics", "spicy", "binimum"]
        private static let others = ["qq", "kugou", "lrclib"]
        /// Every site in the order `Lyrics.chosen` takes word timing
        private static let ranked = apple + others

        private var byProvider: [String: Lyrics] = [:]
        private(set) var answered: Set<String> = []
        /// Sites reported wrong, read as answering with none so later ones are still waited for
        var ignored: Set<String> = []

        var found: Found {
            Found(
                apple: Self.apple.compactMap { byProvider[$0] }, others: Self.others.compactMap { byProvider[$0] }, answered: answered,
                byProvider: byProvider
            )
        }

        /// Timing from a site every higher one answered without, which Lyrics.chosen takes if it agrees with YouTube's
        var isSettled: Bool {
            for provider in Self.ranked {
                guard answered.contains(provider) else { return false }
                if byProvider[provider]?.isWordSynced == true { return true }
            }
            return false
        }

        private static let dataPrefix: [UInt8] = Array("data:".utf8)

        mutating func feed(_ chunk: some Sequence<UInt8>, buffer: inout [UInt8], awaiting providers: Set<String>?) -> Bool {
            let (newline, carriageReturn): (UInt8, UInt8) = (10, 13)
            for byte in chunk where byte != carriageReturn {
                if byte == newline, buffer.last == newline {
                    read(bytes: buffer)
                    buffer.removeAll(keepingCapacity: true)
                    if providers.map({ answered.isSuperset(of: $0) }) ?? isSettled { return true }
                } else {
                    buffer.append(byte)
                }
            }
            return false
        }

        mutating func read(_ event: String) {
            read(bytes: Array(event.utf8))
        }

        mutating func read(bytes event: [UInt8]) {
            guard let payload = Self.extractData(from: event),
                  payload.first == UInt8(ascii: "{"),
                  let json = try? JSON(data: payload), let provider = json["provider"].string
            else { return }
            answered.insert(provider)
            guard !ignored.contains(provider) else { return }
            let results = json["results"]
            let lyrics: Lyrics? = switch provider {
            case "golyrics": results["lyrics"].string.flatMap { LyricsHub.ttml(LyricsHub.unwrapped($0, "ttml"), LyricsSource.betterLyrics.credit) }
            case "spicy": results["lyrics"].string.flatMap { LyricsHub.ttml($0, LyricsSource.spicyLyrics.credit) }
            case "binimum": results["lyrics"].string.flatMap { LyricsHub.ttml($0, LrcRed.source) }
            case "qq": results["lyrics"].string.flatMap { LyricsHub.qrc(LyricsHub.unwrapped($0, "lyrics")) }
            case "kugou": results["lyrics"].string.flatMap { LRC.lyrics(LyricsHub.unwrapped($0, "lyrics"), source: KuGou.source) }
            case "lrclib": LRCLIB.lyrics(synced: results["synced"].string, plain: results["plain"].string)
            default: nil
            }
            if let lyrics { byProvider[provider] = lyrics }
        }

        /// Pulls the `data:` payload bytes straight out of an SSE event without decoding to a string first
        private static func extractData(from event: [UInt8]) -> Data? {
            let newline: UInt8 = 10
            var firstSlice: ArraySlice<UInt8>?
            var joined: [UInt8]?
            var start = 0
            let count = event.count
            while start < count {
                var end = start
                while end < count, event[end] != newline { end += 1 }
                if end - start >= 5, event[start..<(start + 5)].elementsEqual(dataPrefix) {
                    var bodyStart = start + 5
                    while bodyStart < end, event[bodyStart] == 0x20 || event[bodyStart] == 0x09 { bodyStart += 1 }
                    let slice = event[bodyStart..<end]
                    if joined != nil {
                        joined?.append(contentsOf: slice)
                    } else if let existing = firstSlice {
                        var buffer = [UInt8]()
                        buffer.reserveCapacity(existing.count + slice.count)
                        buffer.append(contentsOf: existing)
                        buffer.append(contentsOf: slice)
                        joined = buffer
                    } else {
                        firstSlice = slice
                    }
                }
                start = end + 1
            }
            if let joined { return Data(joined) }
            return firstSlice.map { Data($0) }
        }
    }

    /// QRC, bare or in QQ Music's XML.
    private static func qrc(_ text: String) -> Lyrics? {
        Tencent.qrc(Tencent.qrcContent(text) ?? text, source: LyricsSource.qqMusic.credit)
    }

    private static func ttml(_ text: String, _ source: String) -> Lyrics? {
        TTML.lyrics(Data(text.utf8), source: source)
    }

    /// Some sites' lyrics come as JSON holding them under `key`.
    private static func unwrapped(_ text: String, _ key: String) -> String {
        guard text.first == "{", let inner = (try? JSON(data: Data(text.utf8)))?[key].string else { return text }
        return inner
    }
}

/// The hub's pass: a JWT good for a day from one address, kept in the Keychain and renewed in the background.
actor HubPass {
    static let shared = HubPass()

    struct Saved: Codable, Equatable {
        var jwt: String
        var issued: Date
        var expiry: Date

        /// Nil unless the JWT says when it was issued and when it lapses.
        init?(jwt: String) {
            let parts = jwt.split(separator: ".")
            guard parts.count == 3 else { return nil }
            guard let data = Data(base64URLEncoded: parts[1]), let claims = try? JSON(data: data),
                  let issued = claims["iat"].double, let expiry = claims["exp"].double
            else { return nil }
            self.jwt = jwt
            self.issued = Date(timeIntervalSince1970: issued)
            self.expiry = Date(timeIntervalSince1970: expiry)
        }
    }

    private static let key = "lyricsHubPass"
    /// After a check that didn't pass, or a pass refused at once, so a failing check isn't run song after song.
    private static let backOff = Duration.seconds(15 * 60)

    /// Stored in a lock so launch registers the check right away with no actor hop
    private nonisolated let checkState = Mutex<(@Sendable () async -> LyricsHub.Check)?>(nil)
    /// Until when a song asked without a pass while one was on its way, as a site's hold, read with no actor hop
    private nonisolated let missedUntil = Mutex<ContinuousClock.Instant?>(nil)
    /// A renewal's longest, past which one hanging outside the check's own limit is neither awaited nor marks songs
    private static let renewalLimit = Duration.seconds(60)
    private lazy var saved: Saved? = Keychain.data(for: Self.key).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
    private var renewal: Task<Void, Never>?
    private var renewalDeadline = ContinuousClock.now
    private var retryAfter = ContinuousClock.now

    nonisolated func use(_ check: @escaping @Sendable () async -> LyricsHub.Check) {
        checkState.withLock { $0 = check }
    }

    /// Whether lyrics fetched since `start` went without the hub while a pass was on its way, so aren't final
    nonisolated func missed(since start: ContinuousClock.Instant) -> Bool {
        missedUntil.withLock { $0.map { $0 > start } ?? false }
    }

    /// The pass, waiting up to `limit` for one on its way, as the check can't be cancelled it's never awaited past that
    func pass(within limit: Duration) async -> String? {
        if let jwt = valid, let saved {
            if Self.renewsEarly(saved, now: .now) { renew() }
            return jwt
        }
        renew()
        guard let renewal, renewing else { return nil }
        let (ended, end) = AsyncStream<Never>.makeStream()
        let timer = Task {
            try? await Task.sleep(for: limit)
            end.finish()
        }
        Task {
            await renewal.value
            end.finish()
        }
        // Also ends when the caller is cancelled
        for await _ in ended {}
        timer.cancel()
        if let valid { return valid }
        noteMiss()
        return nil
    }

    /// Renewed by a song asking in its last tenth, so none finds it lapsed
    static func renewsEarly(_ pass: Saved, now: Date) -> Bool {
        pass.expiry.timeIntervalSince(now) < pass.expiry.timeIntervalSince(pass.issued) / 10
    }

    private var valid: String? {
        saved.flatMap { $0.expiry.timeIntervalSinceNow > 60 ? $0.jwt : nil }
    }

    /// The hub refused `jwt`, as it does once the phone's address changes.
    func refused(_ jwt: String) {
        guard let refused = saved, refused.jwt == jwt else { return }
        if refused.issued.timeIntervalSinceNow > -60 { retryAfter = .now + Self.backOff }
        store(nil)
        renew()
        noteMiss()
    }

    /// Only while a renewal runs, in back-off what was fetched stands, else a failing check would refetch every play
    private func noteMiss() {
        guard renewing else { return }
        let deadline = renewalDeadline
        missedUntil.withLock { $0 = deadline }
    }

    private var renewing: Bool {
        renewal != nil && ContinuousClock.now < renewalDeadline
    }

    private func renew() {
        // Not while the hub is on hold, no pass could be had
        guard renewal == nil, ContinuousClock.now >= retryAfter,
              let check = checkState.withLock({ $0 }), !ThirdParty.shared.isHeld(LyricsHub.host) else { return }
        renewalDeadline = .now + Self.renewalLimit
        renewal = Task {
            let outcome = await check()
            let fresh: Saved? = if case .passed(let token) = outcome { await Self.pass(token) } else { nil }
            renewal = nil
            if let fresh { store(fresh) } else if outcome != .skipped { retryAfter = .now + Self.backOff }
            missedUntil.withLock { $0 = $0.map { min($0, .now) } }
        }
    }

    private func store(_ pass: Saved?) {
        saved = pass
        Keychain.set(pass.flatMap { try? JSONEncoder().encode($0) }, for: Self.key)
    }

    private static func pass(_ token: String) async -> Saved? {
        guard let url = URL(string: "https://\(LyricsHub.host)/verify-turnstile"),
              let body = try? JSONSerialization.data(withJSONObject: ["token": token])
        else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        guard let data = try? await LyricsSite.send(request), let jwt = (try? JSON(data: data))?["jwt"].string else { return nil }
        return Saved(jwt: jwt)
    }
}
