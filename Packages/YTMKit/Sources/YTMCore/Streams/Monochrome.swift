import Foundation
import Synchronization

/// Monochrome's lossless copies, asked only with Lossless on. It's sent a song's title and first artist, its own
/// catalogue id and its session, never anything of YouTube's or the account's. Any doubt leaves YouTube's stream.
public enum Monochrome {
    static let host = "conductor.monochrome.st"
    /// A lossless copy's own key in the play cache, far above any itag YouTube gives, as keys split on the last dash
    public static let itag = 90_000

    /// A FLAC wherever Monochrome points, its first bytes checked and kept, so the engine takes only that file
    public struct Found: Equatable, Sendable {
        public let url: URL
        public let contentLength: Int64
        public let head: Data
        /// When the signed link runs out, where Monochrome said and it's sane
        public let expiry: Date?
    }

    /// Set from the setting, so nothing here reaches Monochrome while it's off; off also ends a check under way and
    /// drops the session and the check's web data
    public static func allow(_ on: Bool) {
        let was = allowed.exchange(on, ordering: .relaxed)
        // Turned back on, the next song asks at once rather than after a rest or a miss from before
        guard !on else { return was ? () : reset() }
        // Off at launch too, dropping a session an app killed mid-way left; WebKit only on a change, as at launch it crashes
        if was { clearCheck.withLock { $0 }?() }
        Task { await pass.forget() }
    }

    /// `clear` drops what the check leaves on the phone, marking it to be at once
    public static func useCheck(
        _ check: @escaping @Sendable () async -> LyricsHub.Check, clear: @escaping @Sendable () -> Void
    ) {
        clearCheck.withLock { $0 = clear }
        pass.use { allowed.load(ordering: .relaxed) ? await check() : .skipped }
    }

    /// Why a song plays as it does, for Stats for nerds; nothing in it names the song or Monochrome's answer
    public enum Outcome: Sendable, Equatable {
        case lossless
        case checking, needsTap, declined, refused, rateLimited, resting
        case checkFailed(LyricsHub.Check.Failure)
        /// A rest after repeated failures, which ends within two hours
        case restingLong
        case noMatch, unavailable, notFLAC, unsupported, otherLength, wrongSize
        case unreadable, unreachable, hostNotAllowed, notPublic, noRanges, timedOut, failedToPlay, expired, stalled, cutOff
        /// The audio's own server, not Monochrome, refused the file or couldn't be reached
        case audioRefused, audioUnreachable
        /// Not answered within the player's grace, so the song started from YouTube; rests nothing
        case late
        case video, upload, noDetails, guess, metered, offline

        /// How long the song isn't asked again: a while for one Monochrome lacks, the run for a file not to trust,
        /// minutes for one that broke off, so it isn't retried in a loop
        var missLasts: Duration? {
            switch self {
            case .noMatch, .unavailable: .seconds(30 * 60)
            case .notFLAC, .unsupported, .otherLength, .wrongSize, .failedToPlay: .seconds(30 * 24 * 60 * 60)
            case .expired, .stalled, .cutOff: .seconds(5 * 60)
            default: nil
            }
        }

        var isMiss: Bool { missLasts != nil }
        /// Monochrome or the audio's host is in trouble, so the songs after don't wait on it for a while; never one bad file
        var rests: Bool {
            [.refused, .rateLimited, .unreadable, .unreachable, .hostNotAllowed, .notPublic, .noRanges, .timedOut, .stalled, .audioRefused, .audioUnreachable]
                .contains(self)
        }
        /// A file that passed the probe and failed after, or a host re-pointed off the public internet, which three
        /// times running says the host's in trouble; a link running out isn't the host's fault
        var failedAfterProbe: Bool { [.stalled, .cutOff, .failedToPlay, .notPublic].contains(self) }
    }

    /// The last lookup's outcome for the song with `trackID`
    public static func outcome(for trackID: String) -> Outcome? {
        lookups.withLock { $0.value(for: trackID)?.outcome }
    }

    /// The song has a live miss, so no lossless copy of it is to be played
    public static func misses(_ trackID: String) -> Bool {
        lookups.withLock { $0.value(for: trackID)?.misses(at: .now) ?? false }
    }

    /// Told when streams kept ahead are stale: a session landed, so songs readied without one can be asked again, or a
    /// rest began, so only lossless ones, from a host in trouble, are let go
    public static func whenStreamsStale(_ action: @escaping @Sendable (_ onlyLossless: Bool) -> Void) {
        streamsStale.withLock { $0 = action }
    }

    /// As at launch, bar the session
    static func reset() {
        lookups.withLock { $0.removeAll() }
        streaks.withLock { $0 = Streaks() }
        rest.withLock { $0 = .now }
    }

    /// Why a song plays from YouTube, resting Monochrome if it says to; true when a live miss was kept over it.
    /// `counts` false for a failure the listener's own seek brought on, so it never adds to the streak
    @discardableResult
    public static func note(_ outcome: Outcome, for trackID: String, counts: Bool = true) -> Bool {
        let now = ContinuousClock.now
        // A live miss outlasts later notes and shorter misses, and isn't renewed by being looked up
        let kept = lookups.withLock { cache in
            let old = cache.value(for: trackID)
            if let old, old.misses(at: now), old.outcome == outcome || old.until.map({ $0 >= now + (outcome.missLasts ?? .zero) }) == true {
                return true
            }
            let until = outcome.missLasts.map { now + $0 }
            cache.set(Lookup(id: outcome.isMiss ? nil : old?.id, outcome: outcome, until: until), for: trackID)
            return false
        }
        // A rest still begins under a kept miss, as the host's trouble isn't this song's
        if outcome.rests { restNow() }
        guard !kept else { return true }
        if counts, outcome.failedAfterProbe { count(true, \.failed) }
        return false
    }

    /// A lossless song played to its end or a good while, so the host is fine
    public static func playedThrough() {
        streaks.withLock { $0.failed = 0; $0.trips = 0 }
    }

    struct Streaks {
        var failed = 0
        var slow = 0
        /// Failed streaks since a song last played through, each resting longer
        var trips = 0
    }

    /// Three in a row rest Monochrome, so trouble that passes each probe doesn't cost every song a restart or a wait
    private static func count(_ hit: Bool, _ streak: WritableKeyPath<Streaks, Int>) {
        let length = streaks.withLock { streaks -> Duration? in
            streaks[keyPath: streak] = hit ? streaks[keyPath: streak] + 1 : 0
            guard streaks[keyPath: streak] >= 3 else { return nil }
            streaks[keyPath: streak] = 0
            guard streak == \.failed else { return restLength }
            streaks.trips += 1
            return failedRests[min(streaks.trips, failedRests.count) - 1]
        }
        if let length { restNow(for: length) }
    }

    static var restingUntil: ContinuousClock.Instant {
        rest.withLock { $0 }
    }

    /// Never cuts a longer rest short, and tells the player only as one begins
    private static func restNow(for length: Duration = restLength) {
        let now = ContinuousClock.now
        let begins = rest.withLock { until in
            defer { until = max(until, now + length) }
            return until <= now
        }
        if begins { streamsStale.withLock { $0 }?(true) }
    }

    private static func settle(_ trackID: String, _ change: (Lookup?) -> Lookup) {
        lookups.withLock { cache in
            let next = change(cache.value(for: trackID))
            cache.set(next, for: trackID)
        }
    }

    /// `track`'s lossless copy, nil on any doubt; a failure rests Monochrome so the songs after don't wait on it
    public static func stream(for track: Track) async -> Found? {
        guard allowed.load(ordering: .relaxed) else { return nil }
        guard ContinuousClock.now >= restingUntil else {
            note(restingUntil - .now > restLength ? .restingLong : .resting, for: track.id)
            return nil
        }
        let (found, outcome): (Found?, Outcome?) = switch await LyricsSite.withinResult(deadline, { await lookUp(track, fetch: send) }) {
        case .answered(let answer): answer
        case .failed: (nil, Task.isCancelled ? nil : .timedOut)
        }
        // Cancelled or turned off part way, which says nothing of Monochrome
        guard let outcome else { return nil }
        // A miss noted while this was asked wins, as a file not to trust
        return note(outcome, for: track.id) ? nil : found
    }

    typealias Fetch = @Sendable (URLRequest) async throws -> Data?

    /// `sessions` stands in for the real pass in tests, which leave the Keychain alone; no outcome when turned off
    /// or for a miss kept, which was noted already and would rest Monochrome afresh
    static func lookUp(
        _ track: Track, sessions: @Sendable () async throws -> String = session, fetch: @escaping Fetch
    ) async -> (found: Found?, outcome: Outcome?) {
        guard allowed.load(ordering: .relaxed) else { return (nil, nil) }
        // A podcast episode is never a song Monochrome has, so its title isn't sent
        if track.isVideo || track.isEpisode { return (nil, .video) }
        if track.isUpload { return (nil, .upload) }
        guard let duration = track.duration.map(Double.init), let artist = LyricsMatch.artist(track) else { return (nil, .noDetails) }
        let known = lookups.withLock { $0.value(for: track.id) }
        if let known, known.misses(at: .now) { return (nil, nil) }
        do {
            // Before searching, so no title goes out while no session can be had
            var held = try await sessions()
            // Timed from here, so a check under way isn't Monochrome being slow, and only lookups that send count;
            // one given up on early says only that it was slow, if it was
            let asked = ContinuousClock.now
            defer {
                let waited = ContinuousClock.now - asked
                let slow = waited > slowAfter || Task.isCancelled && waited >= givenUpAfter
                if slow || !Task.isCancelled { count(slow, \.slow) }
            }
            let id: String
            if let kept = known?.id {
                id = kept
            } else {
                let text = "\(artist) \(LyricsMatch.title(track.title))"
                let rows = try await ask(session: &held, sessions: sessions, fetch: fetch) {
                    try request("/catalog/search/tracks", ["q": text, "limit": String(searchLimit), "s": $0])
                }
                guard let hit = try match(track, in: candidates(in: rows)) else { return (nil, .noMatch) }
                // Kept through a failure after, so a retry skips the search
                settle(track.id) { Lookup(id: hit, outcome: $0?.outcome, until: $0?.until) }
                id = hit
            }
            let answer = try await ask(session: &held, sessions: sessions, fetch: fetch) {
                try request("/v2/play/\(id)", ["q": "lossless", "s": $0])
            }
            guard let answer else { throw Stop(outcome: .unavailable) }
            let link = try link(in: answer)
            return try await (probe(link.url, expiry: link.expiry, duration: duration), .lossless)
        } catch is Withheld {
            return (nil, nil)
        } catch {
            return (nil, outcome(of: error))
        }
    }

    /// What went wrong, in the user's terms
    static func outcome(of error: any Error) -> Outcome {
        if let stop = error as? Stop { return stop.outcome }
        if error is HTTP.NotPublic { return .notPublic }
        if error is URLError { return .unreachable }
        guard let error = error as? YTMError else { return .unreadable }
        switch error.status {
        case 401, 403: return .refused
        case 429, 503: return .rateLimited
        case .some: return .unreadable
        case nil: return error.kind == .network ? .unreachable : error.kind == .refused ? .hostNotAllowed : .unreadable
        }
    }

    struct Candidate: Sendable {
        let id: String
        let title: String
        let artist: String
        let duration: Double?
        /// Nil where the row doesn't say
        let explicit: Bool?
    }

    /// Search rows that can play, durations in seconds; throws for an answer that isn't a search's, so it's no miss
    static func candidates(in data: Data?) throws -> [Candidate] {
        guard let data, let json = try? JSON(data: data), json["tracks"].isArray else { throw YTMError.unreadable }
        return json["tracks"].elements.prefix(searchLimit).compactMap { row in
            guard row["playable"].bool != false, let id = id(row["trackId"]) ?? id(row["id"]), let title = row["title"].string
            else { return nil }
            var artists = row["artistNames"].array.compactMap(\.string)
            if artists.isEmpty { artists = row["artists"].array.compactMap { $0["displayName"].string ?? $0["name"].string } }
            artists = artists.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            guard !artists.isEmpty else { return nil }
            // Milliseconds, though older answers gave seconds
            let duration = row["duration"].double.map { $0 > 10_000 ? $0 / 1000 : $0 }
            return Candidate(
                id: id, title: title, artist: artists.joined(separator: ", "), duration: duration, explicit: row["explicit"].bool
            )
        }
    }

    /// The same recording or none: the same title to its last bracket and dash, a shared artist, within 3 s and marked
    /// as explicit as the song is; the nearest length of those
    static func match(_ track: Track, in rows: [Candidate]) -> String? {
        guard let length = track.duration.map(Double.init) else { return nil }
        let same = rows.filter {
            LyricsMatch.sameTitle(track.title, $0.title) && LyricsMatch.sameSong(track, title: $0.title, artist: $0.artist, duration: $0.duration)
        }
        // Never another cut: an explicit song takes only rows marked explicit, an unmarked one, perhaps clean behind
        // the explicit filter, only when every row is marked clean
        let fits = track.isExplicit ? same.filter { $0.explicit == true } : same.allSatisfy { $0.explicit == false } ? same : []
        return fits.compactMap { row in row.duration.map { (id: row.id, off: abs($0 - length)) } }.min { $0.off < $1.off }?.id
    }

    /// Only plain ids, as one goes into a path; Monochrome's own start "x:"
    private static func id(_ value: JSON) -> String? {
        guard let id = value.string ?? value.int.map(String.init), (1...64).contains(id.utf8.count),
              id.utf8.allSatisfy({ idBytes.contains($0) })
        else { return nil }
        return id
    }

    /// The stream's address, resolved against the API and held to the public-host rule, and when its link runs out,
    /// as unix seconds, trusted no further than a YouTube stream is kept; one ending within minutes is no use
    static func link(in data: Data, now: Date = .now) throws -> (url: URL, expiry: Date?) {
        guard let json = try? JSON(data: data), let address = json["url"].string, (1...4096).contains(address.utf8.count),
              let base = URL(string: "https://\(host)/"), let url = URL(string: address, relativeTo: base)?.absoluteURL
        else { throw Stop(outcome: .unreadable) }
        guard HTTP.isLosslessStream(url) else { throw Stop(outcome: .hostNotAllowed) }
        let expiry = json["exp"].double.map { min(Date(timeIntervalSince1970: $0), now + 3 * 60 * 60) }
        if let expiry, expiry < now + 3 * 60 { throw Stop(outcome: .expired) }
        return (url, expiry)
    }

    /// What a FLAC's STREAMINFO, its first block, says of the file
    struct Head: Equatable {
        let rate: Int
        let channels: Int
        let bits: Int
        let samples: Int64

        var seconds: Double { Double(samples) / Double(rate) }

        /// A FLAC is never much over the PCM it decodes to, nor music far under, and art takes a few MB at most
        func fits(_ total: Int64) -> Bool {
            let pcm = samples * Int64(channels * bits) / 8
            return total >= pcm / 10 && total <= pcm + pcm / 50 + 8 << 20
        }
    }

    /// The head's STREAMINFO, refused as the engine's FLAC reader would refuse it, so nothing more is fetched
    static func head(in data: Data) throws -> Head {
        let bytes = [UInt8](data.prefix(headLength))
        guard bytes.count == headLength, bytes.starts(with: Array("fLaC".utf8)), bytes[4] & 0x7F == 0,
              bytes[5] == 0, bytes[6] == 0, bytes[7] == 34
        else { throw Stop(outcome: .notFLAC) }
        let minBlock = Int(bytes[8]) << 8 | Int(bytes[9])
        let maxBlock = Int(bytes[10]) << 8 | Int(bytes[11])
        let maxFrame = Int(bytes[15]) << 16 | Int(bytes[16]) << 8 | Int(bytes[17])
        let rate = Int(bytes[18]) << 12 | Int(bytes[19]) << 4 | Int(bytes[20]) >> 4
        let channels = Int(bytes[20] >> 1 & 0x7) + 1
        let bits = (Int(bytes[20] & 1) << 4 | Int(bytes[21]) >> 4) + 1
        let samples = bytes[22...25].reduce(Int64(bytes[21] & 0x0F)) { $0 << 8 | Int64($1) }
        guard (8_000...192_000).contains(rate), channels <= 2, [16, 20, 24].contains(bits), samples > 0,
              (16...32_768).contains(maxBlock), (16...maxBlock).contains(minBlock), maxFrame <= 0xFFFF
        else { throw Stop(outcome: .unsupported) }
        return Head(rate: rate, channels: channels, bits: bits, samples: samples)
    }

    /// The file's whole length, from exactly the slice asked of its first bytes
    static func length(inContentRange header: String?) -> Int64? {
        let prefix = "bytes 0-\(headLength - 1)/"
        guard let header, header.hasPrefix(prefix), header.utf8.dropFirst(prefix.utf8.count).allSatisfy({ (48...57).contains($0) }),
              let total = Int64(header.dropFirst(prefix.count)), total > headLength, total <= 1 << 30
        else { return nil }
        return total
    }

    /// Lossless off: no answer, and nothing kept
    struct Withheld: Error {}

    /// Stops a lookup with the outcome to show
    struct Stop: Error {
        let outcome: Outcome
    }

    /// One song's catalogue id once matched, and how its last lookup went, a miss until `until`
    private struct Lookup: Sendable {
        let id: String?
        let outcome: Outcome?
        let until: ContinuousClock.Instant?

        func misses(at now: ContinuousClock.Instant) -> Bool { until.map { now < $0 } ?? false }
    }

    private static let allowed = Atomic(false)
    private static let rest = Mutex(ContinuousClock.now)
    /// Most of a song's wait for its stream, the session's check included
    private static let deadline = Duration.seconds(6)
    private static let restLength = Duration.seconds(2 * 60)
    /// A lookup this slow, three times running, rests Monochrome rather than hold up every song
    private static let slowAfter = Duration.seconds(3)
    /// Given up on this long after asking, as the player's grace does, a lookup was too slow to wait for
    private static let givenUpAfter = Duration.seconds(2)
    /// A host failing streak after streak rests longer each time, never for good
    private static let failedRests: [Duration] = [restLength, .seconds(30 * 60), .seconds(2 * 60 * 60)]
    private static let streaks = Mutex(Streaks())
    /// How long a song waits on a check under way, which then carries on for the next
    private static let passWait = Duration.seconds(3)
    private static let searchLimit = 8
    private static let answerLimit = 256 << 10
    /// The bytes the probe reads, up to the end of STREAMINFO
    public static let headLength = 42
    private static let idBytes = Set("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-_:".utf8)
    /// Each song's lookup, for as long as the app runs
    private static let lookups = Mutex(LRUCache<String, Lookup>(limit: 512))
    private static let clearCheck = Mutex<(@Sendable () -> Void)?>(nil)
    private static let streamsStale = Mutex<(@Sendable (Bool) -> Void)?>(nil)
    /// A song went without a session, so the next one landing readies songs again; a plain renewal leaves them be
    private static let wentWithout = Atomic(false)
    /// Renewed only in its last hour, as each check may want the listener's tap, given time for a tap on the app's card
    private static let pass = HubPass(
        key: "monochromeSession", host: host, renewalLimit: .seconds(180), renewWithin: .seconds(60 * 60), declinable: true,
        unreachableBackOff: .seconds(30), longestBackOff: .seconds(4 * 60 * 60), checkGap: .seconds(10 * 60)
    ) { token in
        let fresh = try saved(fromAnswer: await HubPass.reaching { try await exchange(token) }, now: .now)
        if fresh != nil, wentWithout.exchange(false, ordering: .relaxed) { streamsStale.withLock { $0 }?(false) }
        return fresh
    }

    private static let send = gated { try await LyricsSite.send($0, limit: answerLimit, allowing: host) }

    /// One of the two ways out, with the probe, so nothing leaves once Lossless is off, whatever was awaited before
    static func gated(_ fetch: @escaping Fetch) -> Fetch {
        { request in
            guard allowed.load(ordering: .relaxed) else { throw Withheld() }
            return try await fetch(request)
        }
    }

    /// Mobile data, hotspots and Low Data Mode refused by the system itself, not only by Lily's reading of the network
    private static func cheapOnly(_ request: inout URLRequest) {
        // 5G set to allow more data isn't marked expensive, so mobile data is refused by name too
        request.allowsCellularAccess = false
        request.allowsExpensiveNetworkAccess = false
        request.allowsConstrainedNetworkAccess = false
    }

    private static func request(_ path: String, _ items: KeyValuePairs<String, String?> = [:]) throws -> URLRequest {
        guard let url = LyricsSite.url(host, path, items) else { throw YTMError.unreadable }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        cheapOnly(&request)
        return request
    }

    /// Asks with the held session, and should Monochrome refuse it, as after the phone's address changes, once more
    /// with a fresh one
    private static func ask(
        session held: inout String, sessions: () async throws -> String, fetch: Fetch, _ make: (String?) throws -> URLRequest
    ) async throws -> Data? {
        do {
            return try await fetch(make(nonEmpty(held)))
        } catch let error as YTMError where error.status == 401 {
            await pass.refused(held)
            held = try await sessions()
            do {
                return try await fetch(make(nonEmpty(held)))
            } catch let error as YTMError where error.status == 401 {
                // A fresh session refused too backs the pass off, so the check isn't run song after song
                await pass.refused(held)
                throw error
            }
        }
    }

    private static func session() async throws -> String {
        if let session = await pass.pass(within: passWait) { return session }
        wentWithout.store(true, ordering: .relaxed)
        if ThirdParty.shared.isHeld(host) { throw Stop(outcome: .rateLimited) }
        throw switch await pass.miss() {
        case .checking: Stop(outcome: .checking)
        case .failed(let failure): Stop(outcome: .checkFailed(failure))
        case .needsTap: Stop(outcome: .needsTap)
        case .declined: Stop(outcome: .declined)
        case .refused: Stop(outcome: .refused)
        case .unreachable: Stop(outcome: .unreachable)
        }
    }

    /// An empty session is Monochrome saying none is needed
    private static func nonEmpty(_ session: String) -> String? {
        session.isEmpty ? nil : session
    }

    /// The engine reads by range, so only a 206 with its length will play; a miss for a file that isn't FLAC, one
    /// the engine couldn't play, one whose own length is another recording's or whose size doesn't fit it
    private static func probe(_ url: URL, expiry: Date?, duration: Double) async throws -> Found {
        guard allowed.load(ordering: .relaxed) else { throw Withheld() }
        guard let host = url.host() else { throw Stop(outcome: .hostNotAllowed) }
        // A public name can still point at the phone's own network
        switch await HostAllowlist.resolvesPublicly(url) {
        case nil: throw Stop(outcome: .audioUnreachable)
        case false?: throw Stop(outcome: .notPublic)
        case true?: break
        }
        // Turned off while the name resolved
        guard allowed.load(ordering: .relaxed) else { throw Withheld() }
        var request = LyricsSite.prepared(URLRequest(url: url))
        request.setValue("bytes=0-\(headLength - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        cheapOnly(&request)
        let body: Data?, response: HTTPURLResponse
        do {
            (body, response) = try await HTTP.boundedData(
                for: request, session: HTTP.lossless, limit: headLength, policy: .success, allowing: host, sameHost: true,
                admittingAddress: HostAllowlist.admitsAddress
            )
        } catch {
            // The audio's server failing isn't Monochrome's doing
            let failed = outcome(of: error)
            throw Stop(outcome: failed == .refused ? .audioRefused : failed == .unreachable ? .audioUnreachable : failed)
        }
        // An encoded body's bytes aren't the file's, so its ranges wouldn't line up
        let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
        guard response.statusCode == 206, let body, encoding == "identity",
              let length = length(inContentRange: response.value(forHTTPHeaderField: "Content-Range"))
        else { throw Stop(outcome: .noRanges) }
        let head = try head(in: body)
        guard abs(head.seconds - duration) <= 3 else { throw Stop(outcome: .otherLength) }
        guard head.fits(length) else { throw Stop(outcome: .wrongSize) }
        return Found(url: url, contentLength: length, head: body, expiry: expiry)
    }

    private static func exchange(_ token: String) async throws -> Data? {
        var request = try request("/session")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["token": token])
        return try await send(request)
    }

    /// `{session, expires}`, an empty session meaning none is needed for a while
    static func saved(fromAnswer data: Data?, now: Date) -> HubPass.Saved? {
        guard let data, let json = try? JSON(data: data), let session = json["session"].string, session.utf8.count <= 4096
        else { return nil }
        let expires = json["expires"].double.map(Date.init(timeIntervalSince1970:))
        // One about to lapse is refused, as it'd never be used and asking again at once would run the check every song
        if !session.isEmpty, let expires, expires <= now + 10 * 60 { return nil }
        let expiry = if !session.isEmpty, let expires { min(expires, now + 30 * 24 * 60 * 60) } else { now + 40 * 60 }
        return HubPass.Saved(jwt: session, issued: now, expiry: expiry)
    }
}

extension ResolvedStream {
    /// Monochrome's copy of the song `youtube` is, which keeps YouTube's loudness as it has none of its own. No
    /// `asked`, so a kept copy plays online only when YouTube's fails and never goes to Downloads
    public init(lossless found: Monochrome.Found, over youtube: ResolvedStream, duration: Double) {
        self.init(
            url: found.url, headers: ["User-Agent": "Lily"], itag: Monochrome.itag, codec: .flac, contentLength: found.contentLength,
            bitrate: duration > 0 ? Int(min(Double(found.contentLength) * 8 / duration, Double(Int32.max))) : 0, duration: duration,
            loudnessDb: youtube.levelledLoudnessDb
        )
        losslessHead = found.head
        losslessExpiry = found.expiry
    }

    public var isLossless: Bool { itag == Monochrome.itag }
}
