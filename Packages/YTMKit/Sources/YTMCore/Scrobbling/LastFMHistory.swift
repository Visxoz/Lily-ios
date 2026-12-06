import Foundation

extension LastFMAPI {
    /// The most a page holds
    private static let perPage = 200
    /// Tries for each page, as a long read can meet a passing refusal
    private static let attempts = 3

    @concurrent
    static func scrobbles(
        of user: String, in window: DateInterval, keys: Keys, progress: @Sendable (Int, Int) async -> Void
    ) async throws -> ListeningHistory {
        var history = ListeningHistory(source: .lastFM)
        var page = 1
        while true {
            let reply = try await recentTracks(of: user, in: window, page: page, keys: keys)
            let tracks = reply["recenttracks", "track"]
            var dated = 0
            for track in tracks.isObject ? [tracks] : tracks.array {
                // The song playing now has no date
                guard let time = track["date", "uts"].double else { continue }
                dated += 1
                history.append(
                    title: track["name"].string ?? "", artist: track["artist", "#text"].string ?? "",
                    album: track["album", "#text"].string ?? "", at: Date(timeIntervalSince1970: time)
                )
            }
            // Ends on a page with no scrobbles too, should the count be missing
            let pages = reply["recenttracks", "@attr", "totalPages"].int
            await progress(page, max(pages ?? page, page))
            guard dated > 0, page < pages ?? .max else { return history }
            page += 1
        }
    }

    private static func recentTracks(of user: String, in window: DateInterval, page: Int, keys: Keys) async throws -> JSON {
        let params: Params = [
            ("user", user), ("limit", String(perPage)), ("page", String(page)),
            ("from", String(Int(window.start.timeIntervalSince1970))), ("to", String(Int(window.end.timeIntervalSince1970))),
        ]
        var attempt = 1
        while true {
            do {
                return try await call("user.getRecentTracks", params, keys: keys)
            } catch Failure.failed(_) where attempt < attempts {
                // Only a passing failure, as a refusal or a revoked account stays so
                try await Task.sleep(for: .seconds(2 * attempt))
                attempt += 1
            }
        }
    }
}
