import Foundation
import Synchronization

/// Better Lyrics' hub: Apple Music's, Spicy Lyrics', lrc.red's, QQ Music's, KuGou's and LRCLIB's lyrics in one
/// answer, behind a day's pass got only by passing Cloudflare's check in a browser, which the app runs.
public enum LyricsHub {
    public static let host = "lyrics.api.dacubeking.com"

    /// How a run of Cloudflare's check went.
    public enum Check: Equatable, Sendable {
        case passed(token: String)
        case failed(Failure)
        /// It couldn't run then, as with the app in the background, so it runs again with the next song.
        case skipped
        /// The widget showed itself for a tap, which a check out of sight can't have
        case needsTap
        /// The listener turned the tap down; a declinable pass runs none again until forgotten or the app relaunches
        case declined

        /// Why a check didn't pass, short and safe to show the listener
        public enum Failure: Sendable {
            case noBox, oddBox, refusedBox, pageFailed, timedOut
        }
    }

    public static func useCheck(_ check: @escaping @Sendable () async -> Check) {
        HubPass.shared.use(check)
    }

    struct Found: Equatable, Sendable {
        /// Apple Music's lyrics and those like them, best first.
        var apple: [Lyrics] = []
        var others: [Lyrics] = []
        /// Sites already answered, lyrics or none, so not asked again, asksLrcRedNow drops binimum unless lrc.red searches alike
        var answered: Set<String> = []
        /// Each site's lyrics by the hub's name for it
        var byProvider: [String: Lyrics] = [:]

        func filtered(ignoring ignored: Set<String>) -> Found {
            guard !ignored.isEmpty else { return self }
            return Found(byProvider: byProvider.filter { !ignored.contains($0.key) }, answered: answered)
        }
    }

    /// Reuses recent hub answers across source picker opens and wrong-source reports without a second SSE stream
    final class Cache: Sendable {
        private struct Entry: Sendable {
            var found: Found
            var expiry: ContinuousClock.Instant
        }

        private static let lifetime = Duration.seconds(120)

        private let entries: Mutex<LRUCache<LyricsRecording, Entry>>

        init(limit: Int = 16) {
            entries = Mutex(LRUCache(limit: limit))
        }

        func value(
            for key: LyricsRecording, awaiting providers: Set<String>? = nil, ignoring ignored: Set<String> = [],
            now: ContinuousClock.Instant = .now
        ) -> Found? {
            entries.withLock { entries in
                guard let entry = entries.value(for: key) else { return nil }
                guard now < entry.expiry else {
                    entries.remove(key)
                    return nil
                }
                let filtered = entry.found.filtered(ignoring: ignored)
                let sufficient = if let providers {
                    filtered.answered.isSuperset(of: providers.subtracting(ignored))
                } else {
                    Events.isSettled(answered: filtered.answered, byProvider: filtered.byProvider, ignored: ignored)
                }
                return sufficient ? filtered : nil
            }
        }

        func store(
            _ found: Found, for key: LyricsRecording, ignoring ignored: Set<String> = [],
            now: ContinuousClock.Instant = .now
        ) {
            // Ignored providers were dropped without parsing, so don't record them as misses for later callers
            let usableAnswered = found.answered.subtracting(ignored)
            guard !usableAnswered.isEmpty || !found.byProvider.isEmpty else { return }
            entries.withLock { entries in
                var byProvider: [String: Lyrics] = [:]
                var answered = Set<String>()
                if let existing = entries.peek(key), now < existing.expiry {
                    byProvider = existing.found.byProvider
                    answered = existing.found.answered
                }
                byProvider.merge(found.byProvider) { _, new in new }
                answered.formUnion(usableAnswered)
                entries.set(Entry(found: Found(byProvider: byProvider, answered: answered), expiry: now + Self.lifetime), for: key)
            }
        }
    }

    /// Nil without a pass after a short wait for one on its way, or on failure, `providers` read until they answer
    static func lyrics(
        for track: Track, awaiting providers: Set<String>? = nil,
        ignoring ignored: Set<String> = []
    ) async -> Found? {
        let recording = LyricsRecording(track)
        if let cached = cache.value(for: recording, awaiting: providers, ignoring: ignored) { return cached }
        guard let jwt = await HubPass.shared.pass(within: passWait), let url = URL(string: "https://\(host)/v2/lyrics") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = LyricsSite.query([
            "videoId": track.id, "song": track.title, "artist": track.artistNames, "duration": track.duration.map(String.init), "token": jwt,
        ]).map { Data($0.utf8) }
        // A song loading while fetched ahead shares one answer
        let key = Read(track: recording, providers: providers, ignored: ignored)
        return try? await reads.value(for: key) { [request] in
            if let cached = cache.value(for: recording, awaiting: providers, ignoring: ignored) { return cached }
            let result = await read(request, jwt: jwt, awaiting: providers, ignoring: ignored)
            if let result { cache.store(result, for: recording, ignoring: ignored) }
            return result
        }
    }

    private struct Read: Hashable, Sendable {
        let track: LyricsRecording
        let providers: Set<String>?
        let ignored: Set<String>
    }

    private static let cache = Cache()
    private static let reads = Joined<Read, Found?>()
    /// How long a song waits on a check under way, as the other sites' lyrics wait on the hub's
    private static let passWait = Duration.seconds(5)
    /// Caps trickled SSE streams so whatever arrived already returns instead of stalling lyrics
    private static let readDeadline = Duration.seconds(8)

    private static func read(
        _ request: URLRequest, jwt: String, awaiting providers: Set<String>?,
        ignoring ignored: Set<String>
    ) async -> Found? {
        let start = ContinuousClock.now
        let chunks: AsyncThrowingStream<Data, any Error>
        do {
            chunks = try await ThirdParty.shared.chunks(for: LyricsSite.prepared(request))
        } catch let error as YTMError where error.status == 403 {
            await HubPass.shared.refused(jwt)
            return nil
        } catch {
            return nil
        }
        let elapsed = ContinuousClock.now - start
        guard elapsed < readDeadline else { return nil }
        return await found(
            streamingChunks: chunks, awaiting: providers, ignoring: ignored, deadline: readDeadline - elapsed
        )
    }

    /// Holds `Events` behind a reference-counted lock so a deadline task group can read partial results safely
    private final class EventBuffer: Sendable {
        private let events: Mutex<Events>

        init(ignored: Set<String>) {
            events = Mutex(Events(ignored: ignored))
        }

        func feed(_ chunk: Data, awaiting providers: Set<String>?) -> Bool {
            events.withLock { $0.feed(chunk, awaiting: providers) }
        }

        func finish() {
            events.withLock { $0.finish() }
        }

        var found: Found {
            events.withLock { $0.found }
        }
    }

    private static func drain<Chunks: AsyncSequence>(
        _ chunks: Chunks, into buffer: EventBuffer, awaiting providers: Set<String>?
    ) async where Chunks.Element == Data {
        do {
            for try await chunk in chunks {
                if buffer.feed(chunk, awaiting: providers) { return }
            }
            buffer.finish()
        } catch {
            // What came is kept, as each site's lyrics are whole in its own event
        }
    }

    /// Each site's data event as chunks arrive, ending early once nothing still to come can beat what has or at `deadline`
    static func found<Chunks: AsyncSequence & Sendable>(
        streamingChunks chunks: Chunks, awaiting providers: Set<String>? = nil,
        ignoring ignored: Set<String> = [], deadline: Duration = LyricsHub.readDeadline
    ) async -> Found where Chunks.Element == Data {
        let buffer = EventBuffer(ignored: ignored)
        _ = await LyricsSite.withinResult(deadline) { await drain(chunks, into: buffer, awaiting: providers) }
        return buffer.found
    }

    /// The events read so far, by site.
    struct Events: Sendable {
        /// Apple Music's kind, best first, then the others.
        static let apple = ["golyrics", "spicy", "binimum"]
        static let others = ["qq", "kugou", "lrclib"]
        /// Every site in the order `Lyrics.chosen` takes word timing
        static let ranked = apple + others

        private var byProvider: [String: Lyrics] = [:]
        private(set) var answered: Set<String> = []
        /// Sites reported wrong, read as answering with none so later ones are still waited for
        var ignored: Set<String> = []

        init(ignored: Set<String> = []) {
            self.ignored = ignored
        }

        var found: Found {
            Found(byProvider: byProvider, answered: answered)
        }

        /// Stop at the best remaining word timing, or once every usable site has answered
        var isSettled: Bool {
            Self.isSettled(answered: answered, byProvider: byProvider, ignored: ignored)
        }

        static func isSettled(answered: Set<String>, byProvider: [String: Lyrics], ignored: Set<String>) -> Bool {
            for provider in ranked where !ignored.contains(provider) {
                guard answered.contains(provider) else { return false }
                if byProvider[provider]?.isWordSynced == true { return true }
            }
            return true
        }

        private static let dataPrefix = Data("data:".utf8)
        private var partial = Data()
        private var payload = Data()

        /// Most lines fit in a single chunk, so they can go straight to the parser as slices
        mutating func feed(_ chunk: Data, awaiting providers: Set<String>?) -> Bool {
            var start = chunk.startIndex
            // A plain byte scan beats Data.range(of:), which sets up a substring search for every line
            while let end = chunk[start...].firstIndex(of: 10) {
                if consume(chunk[start..<end]), providers.map({ answered.isSuperset(of: $0) }) ?? isSettled { return true }
                start = chunk.index(after: end)
            }
            if start < chunk.endIndex { partial.append(chunk[start...]) }
            return false
        }

        mutating func finish() {
            if !partial.isEmpty { _ = consume(Data()) }
            if !payload.isEmpty { read() }
        }

        private mutating func consume(_ bytes: Data) -> Bool {
            var line = bytes
            if !partial.isEmpty {
                partial.append(bytes)
                line = partial
                partial = Data()
            }
            if line.last == 13 { line = line.dropLast() }
            if line.isEmpty {
                if !payload.isEmpty { read() }
                return true
            } else if line.starts(with: Self.dataPrefix) {
                let value = line.dropFirst(Self.dataPrefix.count).drop { $0 == 0x20 || $0 == 0x09 }
                if payload.isEmpty { payload = value } else { payload.append(value) }
            }
            return false
        }

        private mutating func read() {
            defer { payload = Data() }
            guard payload.first == UInt8(ascii: "{"),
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

extension LyricsHub.Found {
    // Kept out of the struct body so the memberwise init stays available
    init(byProvider: [String: Lyrics], answered: Set<String>) {
        self.init(
            apple: LyricsHub.Events.apple.compactMap { byProvider[$0] },
            others: LyricsHub.Events.others.compactMap { byProvider[$0] },
            answered: answered,
            byProvider: byProvider
        )
    }
}
