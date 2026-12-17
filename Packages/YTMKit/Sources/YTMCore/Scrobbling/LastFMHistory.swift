import Foundation
import Synchronization

extension LastFMAPI {
    /// The most a page holds
    private static let perPage = 200
    /// Tries for each page, as a long read can meet a passing refusal
    private static let attempts = 3
    /// Bounded width and pacing keep parallel pagination safely under Last.fm's 5 req/s rate limit
    static let maxPageConcurrency = 3
    static let maxPendingLookahead = maxPageConcurrency * 4
    private static let minPageInterval: Duration = .milliseconds(220)

    private struct ParsedScrobble: Sendable {
        let title: String
        let artist: String
        let album: String
        let date: Date
    }

    /// Shares request pacing and 429 cooldowns across all page workers and retries
    private final class Pacer: Sendable {
        private let interval: Duration
        private let nextSlot: Mutex<ContinuousClock.Instant>

        init(interval: Duration) {
            self.interval = interval
            nextSlot = Mutex(ContinuousClock.now)
        }

        func waitTurn() async throws {
            while true {
                let waitUntil: ContinuousClock.Instant? = nextSlot.withLock { slot in
                    let now = ContinuousClock.now
                    if now < slot { return slot }
                    slot = now + interval
                    return nil
                }
                guard let waitUntil else { return }
                try await Task.sleep(until: waitUntil)
            }
        }

        func backoff(by wait: Duration) {
            let clamped = min(max(wait, .zero), .seconds(30))
            let until = ContinuousClock.now + clamped
            nextSlot.withLock { slot in
                if until > slot { slot = until }
            }
        }
    }

    @concurrent
    static func scrobbles(
        of user: String, in window: DateInterval, keys: Keys, progress: @Sendable (Int, Int) async -> Void
    ) async throws -> ListeningHistory {
        try await scrobbles(
            progress: progress,
            pageInterval: minPageInterval
        ) { page in
            let params: Params = [
                ("user", user), ("limit", String(perPage)), ("page", String(page)),
                ("from", String(Int(window.start.timeIntervalSince1970))), ("to", String(Int(window.end.timeIntervalSince1970))),
            ]
            return try await call("user.getRecentTracks", params, keys: keys)
        }
    }

    @concurrent
    static func scrobbles(
        progress: @Sendable (Int, Int) async -> Void,
        pageInterval: Duration = .zero,
        fetchPage: @escaping @Sendable (Int) async throws -> JSON
    ) async throws -> ListeningHistory {
        var history = ListeningHistory(source: .lastFM)
        func append(_ items: [ParsedScrobble]) {
            for item in items {
                history.append(title: item.title, artist: item.artist, album: item.album, at: item.date)
            }
        }
        let pacer = Pacer(interval: pageInterval)
        let firstReply = try await fetchWithRetry(page: 1, pacer: pacer, fetchPage: fetchPage)
        let firstTracks = parseTracks(from: firstReply)
        append(firstTracks)
        let totalPages = firstReply["recenttracks", "@attr", "totalPages"].int
        await progress(1, max(totalPages ?? 1, 1))
        guard !firstTracks.isEmpty else { return history }
        // Space page 2 past page 1 so the first pair doesn't fire back to back
        if pageInterval > .zero { pacer.backoff(by: pageInterval) }

        guard let total = totalPages else {
            // Fall back to sequential reads when totalPages is missing
            var page = 2
            while true {
                try await pacer.waitTurn()
                let reply = try await fetchWithRetry(page: page, pacer: pacer, fetchPage: fetchPage)
                let items = parseTracks(from: reply)
                append(items)
                let pages = reply["recenttracks", "@attr", "totalPages"].int
                await progress(page, max(pages ?? page, page))
                guard !items.isEmpty, page < pages ?? .max else { return history }
                page += 1
            }
        }
        guard total > 1 else { return history }

        var nextToLaunch = 2
        var nextToAppend = 2
        var inFlight = 0
        var completed = 1
        var pending: [Int: [ParsedScrobble]] = [:]

        try await withThrowingTaskGroup(of: (Int, [ParsedScrobble]).self) { group in
            while true {
                while nextToLaunch <= total, inFlight < maxPageConcurrency, nextToLaunch - nextToAppend < maxPendingLookahead {
                    try await pacer.waitTurn()
                    let pageNumber = nextToLaunch
                    nextToLaunch += 1
                    inFlight += 1
                    group.addTask {
                        let reply = try await fetchWithRetry(page: pageNumber, pacer: pacer, fetchPage: fetchPage)
                        return (pageNumber, parseTracks(from: reply))
                    }
                }
                guard let (pageNumber, items) = try await group.next() else { break }
                inFlight -= 1
                completed += 1
                await progress(completed, total)
                pending[pageNumber] = items
                while let ready = pending.removeValue(forKey: nextToAppend) {
                    append(ready)
                    nextToAppend += 1
                }
            }
        }
        return history
    }

    private static func parseTracks(from reply: JSON) -> [ParsedScrobble] {
        let tracks = reply["recenttracks", "track"]
        let list = tracks.isObject ? [tracks] : tracks.array
        var parsed: [ParsedScrobble] = []
        parsed.reserveCapacity(list.count)
        for track in list {
            // The song playing now has no date
            guard let time = track["date", "uts"].double else { continue }
            parsed.append(ParsedScrobble(
                title: track["name"].string ?? "",
                artist: track["artist", "#text"].string ?? "",
                album: track["album", "#text"].string ?? "",
                date: Date(timeIntervalSince1970: time)
            ))
        }
        return parsed
    }

    private static func fetchWithRetry(
        page: Int, pacer: Pacer, fetchPage: @escaping @Sendable (Int) async throws -> JSON
    ) async throws -> JSON {
        var attempt = 1
        while true {
            do {
                return try await fetchPage(page)
            } catch Failure.rateLimited(let wait) where attempt < attempts {
                pacer.backoff(by: wait)
                attempt += 1
                try await pacer.waitTurn()
            } catch Failure.failed(_) where attempt < attempts {
                // Only a passing failure, as a refusal or a revoked account stays so
                try await Task.sleep(for: .seconds(2 * attempt))
                attempt += 1
                try await pacer.waitTurn()
            }
        }
    }
}
