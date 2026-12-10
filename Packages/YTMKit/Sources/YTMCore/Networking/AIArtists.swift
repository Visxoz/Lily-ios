import Foundation
import os

/// Artists a community list names as making AI-generated music, kept a day
public enum AIArtists {
    /// Refetched at this age
    public static let freshFor: Duration = .seconds(24 * 60 * 60)

    private static let url = URL(string: "https://\(HTTP.githubFiles)/CennoxX/spotify-ai-blocker/main/SpotifyAiArtists.csv")
    /// Ten times the list today
    private static let limit = 4 << 20
    /// Fewer means a cut-off or wrong answer
    static let minNames = 100
    private static let unread = YTMError(.parse, "The list of AI artists couldn't be read.")
    private static let log = Logger(subsystem: "Lily", category: "AIArtists")

    /// The list and when it is next due, fetched after `ready` unless fresh
    @concurrent
    public static func load(
        held: Bool, store: FileStore, after ready: @Sendable () async -> Void
    ) async throws -> (listed: ListedArtists, due: Duration) {
        try await load(held: held, store: store, session: HTTP.api, after: ready)
    }

    @concurrent
    static func load(
        held: Bool, store: FileStore, session: URLSession, after ready: @Sendable () async -> Void
    ) async throws -> (listed: ListedArtists, due: Duration) {
        let file = store.aiArtists
        let due = dueAfter(file.timeLeft(under: freshFor))
        if due != nil || !held, let csv = try? Data(contentsOf: file), let listed = parse(csv) {
            return (listed, due ?? .zero)
        }
        guard let url else { throw unread }
        await ready()
        // A load replaced or switched off while waiting never fetches
        try Task.checkCancellation()
        let existing = (try? Data(contentsOf: file)).flatMap(parse)
        let listed = try await HTTP.conditionalFile(
            at: file, from: url, existing: existing, session: session,
            allowing: HTTP.githubFiles, limit: limit, log: log, unread: unread, parse: parse
        )
        return (listed, freshFor)
    }

    /// With no timer, a copy within a minute of lapsing is fetched now
    static func dueAfter(_ left: Duration) -> Duration? {
        left > .seconds(60) ? left : nil
    }

    static func parse(_ csv: Data) -> ListedArtists? {
        let listed = ListedArtists(names(String(decoding: csv, as: UTF8.self)))
        return listed.count >= minNames ? listed : nil
    }

    /// Split at the last comma as names hold them, by scalar so `\r` stays in the ID
    static func names(_ csv: String) -> some Sequence<Substring> {
        csv.unicodeScalars.split(separator: "\n").dropFirst().lazy.compactMap { line in
            guard let comma = line.lastIndex(of: ","),
                  let first = line[..<comma].firstIndex(where: { !$0.properties.isWhitespace }),
                  let last = line[..<comma].lastIndex(where: { !$0.properties.isWhitespace })
            else { return nil }
            return Substring(line[first...last])
        }
    }
}
