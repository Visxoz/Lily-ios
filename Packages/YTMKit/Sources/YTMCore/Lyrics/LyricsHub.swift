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

    struct CacheKey: Hashable, Sendable {
        let videoId: String
        let title: String
        let artist: String
        let duration: Int?

        init(_ track: Track) {
            videoId = track.id
            title = track.title
            artist = track.artistNames
            duration = track.duration
        }
    }

    /// Reuses recent hub answers across source picker opens and wrong-source reports without a second SSE stream
    final class Cache: Sendable {
        private struct Entry: Sendable {
            var found: Found
            var expiry: ContinuousClock.Instant
        }

        private let entries: Mutex<LRUCache<CacheKey, Entry>>
        private let lifetime: Duration

        init(limit: Int = 16, lifetime: Duration = .seconds(120)) {
            entries = Mutex(LRUCache(limit: limit))
            self.lifetime = lifetime
        }

        func value(
            for key: CacheKey, awaiting providers: Set<String>? = nil, ignoring ignored: Set<String> = [],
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
            _ found: Found, for key: CacheKey, ignoring ignored: Set<String> = [],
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
                entries.set(Entry(found: Found(byProvider: byProvider, answered: answered), expiry: now + lifetime), for: key)
            }
        }
    }

    /// Nil without a pass after a short wait for one on its way, or on failure, `providers` read until they answer
    static func lyrics(
        for track: Track, awaiting providers: Set<String>? = nil,
        ignoring ignored: Set<String> = []
    ) async -> Found? {
        let cacheKey = CacheKey(track)
        if let cached = cache.value(for: cacheKey, awaiting: providers, ignoring: ignored) { return cached }
        guard let jwt = await HubPass.shared.pass(within: passWait), let url = URL(string: "https://\(host)/v2/lyrics") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = LyricsSite.query([
            "videoId": track.id, "song": track.title, "artist": track.artistNames, "duration": track.duration.map(String.init), "token": jwt,
        ]).map { Data($0.utf8) }
        // A song loading while fetched ahead shares one answer
        let key = Read(track: cacheKey, providers: providers, ignored: ignored)
        return try? await reads.value(for: key) { [request] in
            if let cached = cache.value(for: cacheKey, awaiting: providers, ignoring: ignored) { return cached }
            let result = await read(request, jwt: jwt, awaiting: providers, ignoring: ignored)
            if let result { cache.store(result, for: cacheKey, ignoring: ignored) }
            return result
        }
    }

    private struct Read: Hashable, Sendable {
        let track: CacheKey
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
        } catch let error as YTMError where error.status == 404 {
            return nil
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
        ignoring ignored: Set<String> = [], deadline: Duration? = nil
    ) async -> Found where Chunks.Element == Data {
        let buffer = EventBuffer(ignored: ignored)
        if let deadline {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await drain(chunks, into: buffer, awaiting: providers) }
                group.addTask { try? await Task.sleep(for: deadline) }
                _ = await group.next()
                group.cancelAll()
            }
        } else {
            await drain(chunks, into: buffer, awaiting: providers)
        }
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

/// A pass got by Cloudflare's check, as the hub's JWT good for a day from one address, kept in the Keychain and
/// renewed in the background.
actor HubPass {
    static let shared = HubPass()

    struct Saved: Codable, Equatable, Sendable {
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
            self.init(jwt: jwt, issued: Date(timeIntervalSince1970: issued), expiry: Date(timeIntervalSince1970: expiry))
        }

        /// Named `jwt` still, so a pass kept before stays readable
        init(jwt: String, issued: Date, expiry: Date) {
            (self.jwt, self.issued, self.expiry) = (jwt, issued, expiry)
        }
    }

    /// After a check that didn't pass, or a pass refused at once, so a failing check isn't run song after song.
    private static let backOff = Duration.seconds(15 * 60)

    /// Stored in a lock so launch registers the check right away with no actor hop
    private nonisolated let checkState = Mutex<(@Sendable () async -> LyricsHub.Check)?>(nil)
    /// Until when a song asked without a pass while one was on its way, as a site's hold, read with no actor hop
    private nonisolated let missedUntil = Mutex<ContinuousClock.Instant?>(nil)
    /// A renewal's longest, past which one hanging outside the check's own limit is neither awaited nor marks songs
    private static let defaultRenewalLimit = Duration.seconds(60)
    private let persists: Bool
    private let key: String
    /// Where the pass is spent, no check run while it's on hold
    private let host: String
    private let renewalLimit: Duration
    /// Renewing no earlier than this before expiry, so a long pass whose every check wants a tap is used for its life
    private let renewWithin: Duration?
    /// Whether a check the listener put off holds until `forget`; else it's taken as wanting a tap
    private let declinable: Bool
    /// After an exchange that couldn't reach the server
    private let unreachableBackOff: Duration
    /// The most that passes refused at once in a row back off, doubling from `backOff`
    private let longestBackOff: Duration
    /// The least between a check that passed and the next, so a server refusing each pass can't run checks back to back
    private let checkGap: Duration
    private var refusals = 0
    /// Exchanges in a row that didn't reach the server, the second on waiting out `checkGap` as a refusal would
    private var unreached = 0
    /// Nil when the server turns the token down, throwing when it couldn't be reached
    private let exchange: @Sendable (String) async throws -> Saved?
    private lazy var saved: Saved? = persists ? Keychain.data(for: key).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } : nil
    private var renewal: Task<Void, Never>?
    private var renewalID: UInt64 = 0
    private var renewalWaiters: [UInt64: AsyncStream<Never>.Continuation] = [:]
    private var nextWaiterID: UInt64 = 0
    private var renewalDeadline = ContinuousClock.now
    private var retryAfter = ContinuousClock.now
    private var lastMiss = Miss.checking

    /// Why there's no pass, for the user to see
    enum Miss: Equatable, Sendable {
        case checking, needsTap, declined, refused, unreachable
        case failed(LyricsHub.Check.Failure)
    }

    /// The answer to `send`, nil for any failure but the server not being reached, which is thrown
    static func reaching(_ send: () async throws -> Data?) async throws -> Data? {
        do {
            return try await send()
        } catch let error as URLError {
            throw error
        } catch let error as YTMError where error.kind == .network && error != .unreadable {
            // A garbled answer came from the server, so it backs off as a refusal would
            throw error
        } catch {
            return nil
        }
    }

    init(
        persists: Bool = true,
        key: String = "lyricsHubPass",
        host: String = LyricsHub.host,
        renewalLimit: Duration = HubPass.defaultRenewalLimit,
        renewWithin: Duration? = nil,
        declinable: Bool = false,
        unreachableBackOff: Duration = HubPass.backOff,
        longestBackOff: Duration = HubPass.backOff,
        checkGap: Duration = .zero,
        exchange: @escaping @Sendable (String) async throws -> Saved? = HubPass.pass
    ) {
        self.persists = persists
        self.key = key
        self.host = host
        self.renewalLimit = renewalLimit
        self.renewWithin = renewWithin
        self.declinable = declinable
        self.unreachableBackOff = unreachableBackOff
        self.longestBackOff = longestBackOff
        self.checkGap = checkGap
        self.exchange = exchange
    }

    nonisolated func use(_ check: @escaping @Sendable () async -> LyricsHub.Check) {
        checkState.withLock { $0 = check }
    }

    /// Whether lyrics fetched since `start` went without the hub while a pass was on its way, so aren't final
    nonisolated func missed(since start: ContinuousClock.Instant) -> Bool {
        missedUntil.withLock { $0.map { $0 > start } ?? false }
    }

    /// The pass, waiting up to `limit` for one on its way and never longer, however long the check runs
    func pass(within limit: Duration) async -> String? {
        guard !Task.isCancelled else { return nil }
        if let jwt = valid, let saved {
            if Self.renewsEarly(saved, now: .now, within: renewWithin) { renew() }
            return jwt
        }
        renew()
        guard renewing else { return nil }
        let (ended, end) = AsyncStream<Never>.makeStream()
        let waiterID = nextWaiterID
        nextWaiterID &+= 1
        renewalWaiters[waiterID] = end
        let timer = Task {
            try? await Task.sleep(for: limit)
            end.finish()
        }
        defer {
            timer.cancel()
            renewalWaiters.removeValue(forKey: waiterID)?.finish()
        }
        // Also ends when the caller is cancelled
        for await _ in ended {}
        guard !Task.isCancelled else { return nil }
        if let valid { return valid }
        noteMiss()
        return nil
    }

    /// Renewed by a song asking in its last tenth, or within `within` of expiry if that's later, so none finds it lapsed
    static func renewsEarly(_ pass: Saved, now: Date, within: Duration? = nil) -> Bool {
        let tenth = pass.expiry.timeIntervalSince(pass.issued) / 10
        let early = within.map { min(tenth, Double($0.components.seconds)) } ?? tenth
        return pass.expiry.timeIntervalSince(now) < early
    }

    private var valid: String? {
        saved.flatMap { $0.expiry.timeIntervalSinceNow > 60 ? $0.jwt : nil }
    }

    /// Drops the pass, from the Keychain too, as when its feature is turned off, and ends a renewal under way so it
    /// can't store one after
    func forget() {
        abandonRenewal()
        lastMiss = .checking
        refusals = 0
        unreached = 0
        // Turned back on, a check runs at once rather than after a back-off from before
        retryAfter = .now
        store(nil)
    }

    /// The hub refused `jwt`, as it does once the phone's address changes.
    func refused(_ jwt: String) {
        guard let refused = saved, refused.jwt == jwt else { return }
        if refused.issued.timeIntervalSinceNow > -60 {
            refusals += 1
            retryAfter = .now + min(Self.backOff * (1 << min(refusals - 1, 8)), longestBackOff)
        } else {
            refusals = 0
        }
        // So the status says why nothing runs, never undoing a put-off check
        if lastMiss != .declined, ContinuousClock.now < retryAfter { lastMiss = .refused }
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
        let now = ContinuousClock.now
        if renewal != nil {
            guard now >= renewalDeadline else { return }
            // Abandon a hung renewal so later songs can start a fresh check
            abandonRenewal()
        }
        // Not while the hub is on hold, no pass could be had
        guard now >= retryAfter, lastMiss != .declined,
              let check = checkState.withLock({ $0 }), !ThirdParty.shared.isHeld(host) else { return }
        renewalID &+= 1
        let id = renewalID
        let exchange = self.exchange
        renewalDeadline = now + renewalLimit
        renewal = Task {
            let outcome = await check()
            var fresh = Result<Saved?, any Error>.success(nil)
            if case .passed(let token) = outcome {
                do { fresh = .success(try await exchange(token)) } catch { fresh = .failure(error) }
            }
            finishRenewal(id: id, outcome: outcome, fresh: fresh)
        }
    }

    /// Cancels the renewal under way, its answer no longer taken
    private func abandonRenewal() {
        renewalID &+= 1
        renewal?.cancel()
        renewal = nil
        wakeWaiters()
    }

    func miss() -> Miss {
        renewing ? .checking : lastMiss
    }

    private func finishRenewal(id: UInt64, outcome: LyricsHub.Check, fresh: Result<Saved?, any Error>) {
        guard id == renewalID else { return }
        renewal = nil
        let now = ContinuousClock.now
        if case .failure = fresh {
            lastMiss = .unreachable
            unreached += 1
            retryAfter = now + (unreached > 1 ? max(unreachableBackOff, checkGap) : unreachableBackOff)
            missedUntil.withLock { $0 = $0.map { min($0, now) } }
        } else if case .success(let fresh?) = fresh {
            store(fresh)
            unreached = 0
            retryAfter = now + checkGap
            lastMiss = .checking
            missedUntil.withLock { $0 = $0.map { min($0, now) } }
        } else if outcome == .skipped {
            // In-flight lookups started before a background skip stay provisional
            missedUntil.withLock { $0 = max($0 ?? now, now) }
            lastMiss = .checking
        } else {
            // A passed check with no pass is the server turning its token down
            lastMiss = switch outcome {
            case .passed: .refused
            case .needsTap: .needsTap
            case .declined: declinable ? .declined : .needsTap
            case .failed(let failure): .failed(failure)
            case .skipped: .checking
            }
            if case .passed = outcome { unreached = 0 }
            retryAfter = now + Self.backOff
            missedUntil.withLock { $0 = $0.map { min($0, now) } }
        }
        wakeWaiters()
    }

    private func wakeWaiters() {
        let waiters = renewalWaiters
        renewalWaiters.removeAll()
        for waiter in waiters.values { waiter.finish() }
    }

    private func store(_ pass: Saved?) {
        saved = pass
        guard persists else { return }
        Keychain.set(pass.flatMap { try? JSONEncoder().encode($0) }, for: key)
    }

    private static func pass(_ token: String) async throws -> Saved? {
        guard let url = URL(string: "https://\(LyricsHub.host)/verify-turnstile"),
              let body = try? JSONSerialization.data(withJSONObject: ["token": token])
        else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        guard let data = try await reaching({ try await LyricsSite.send(request) }), let jwt = (try? JSON(data: data))?["jwt"].string
        else { return nil }
        return Saved(jwt: jwt)
    }
}
