/// Lyrics found by a title and artist typed in, from the sites that search by text
public enum LyricsSearch {
    public struct Result: Identifiable, Sendable {
        public let source: LyricsSource
        /// The record's ID at its source, which fetches it again
        public let record: String
        public let title: String
        public let artist: String
        public let duration: Int?
        public let lyrics: Lyrics

        public var id: String { "\(source.rawValue)/\(record)" }
    }

    typealias Site = @Sendable (_ title: String, _ artist: String) async throws -> [Result]

    /// Each searching site, its results listed in this order, a new one is one more line
    private static let sites: [Site] = [
        { try await LRCLIB.search(title: $0, artist: $1) },
        { try await NetEase.search(title: $0, artist: $1) },
    ]

    /// The song's names as the lyrics sites file them, to start the search from
    public static func names(of track: Track) -> (title: String, artist: String) {
        (LyricsMatch.title(LyricsMatch.songTitle(track)), LyricsMatch.artist(track) ?? track.artistNames)
    }

    /// Every site's results, throwing only when every site failed
    @concurrent
    public static func results(title: String, artist: String) async throws -> [Result] {
        try await results(title: title, artist: artist, from: sites)
    }

    /// `sites` lets tests stand in for the real ones
    static func results(title: String, artist: String, from sites: [Site]) async throws -> [Result] {
        guard !JamInvite.isPrivateText(title), !JamInvite.isPrivateText(artist) else { return [] }
        typealias Answer = Swift.Result<[Result], any Error>
        let answers = await withTaskGroup(of: (Int, Answer).self) { group in
            for (index, site) in sites.enumerated() {
                group.addTask {
                    do { return (index, .success(try await site(title, artist))) } catch { return (index, .failure(error)) }
                }
            }
            return await group.reduce(into: [Int: Answer]()) { $0[$1.0] = $1.1 }
        }
        let found = sites.indices.compactMap { try? answers[$0]?.get() }
        if found.isEmpty, case .failure(let error)? = answers.values.first { throw error }
        return found.flatMap(\.self)
    }

    /// A picked record again, by its ID
    static func lyrics(record: String, from source: LyricsSource) async -> Lyrics? {
        switch source {
        case .lrclib: await LyricsSite.within(.seconds(7)) { try await LRCLIB.lyrics(record: record) }
        case .netease: await LyricsSite.within(.seconds(4)) { try await NetEase.lyrics(record: record) }
        case .youtube, .betterLyrics, .spicyLyrics, .qqMusic, .kugou, .lrcRed, .captions: nil
        }
    }
}
