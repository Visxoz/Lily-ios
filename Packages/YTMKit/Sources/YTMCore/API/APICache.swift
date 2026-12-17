import Foundation
import Synchronization

/// Nil kind is the top result, the other keys also serve their filter chips
struct SearchShelfKey: Hashable, Sendable {
    let query: String
    let kind: SearchKind?
    let hl: String
    let gl: String?

    init(query: String, kind: SearchKind?, locale: ContentLocale) {
        self.query = Self.normalise(query)
        self.kind = kind
        hl = locale.hl
        gl = locale.gl
    }

    static func normalise(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// One set of answers and pending reads per account and content locale
final class APICache: Sendable {
    static let searchShelfTTL: Duration = .seconds(5 * 60)

    struct Batch: Hashable, Sendable {
        let token: String
        let endpoint: String
        let mask: String
        let locale: ContentLocale
        let identity: GoogleAuth.Identity?
    }

    let batches = Joined<Batch, JSON>()
    let moods = CachedReads<ContentLocale, MoodsAndGenres>(limit: 1)
    let charts = CachedReads<ContentLocale, BrowseShelves>(limit: 1, lifetime: .seconds(5 * 60))
    let searchShelves = CachedReads<SearchShelfKey, Page>(limit: 32, lifetime: searchShelfTTL)
    let suggestions = CachedReads<String, [String]>(limit: 64)
    let credits = CachedReads<String, [Credit]>(limit: 64)
    let related = CachedReads<String, [Section]>(limit: 8)
    let aiTags = CachedReads<String, Bool>(limit: 256)
    let artistThumbnails = CachedReads<String, String?>(limit: 256)
    let captions = CachedReads<String, Lyrics?>(limit: 16, lifetime: .seconds(120))
    let radios = Joined<String, [Track]>()
    let playlistRadios = Joined<String, [Track]>()
    let accounts = Joined<GoogleAuth.Identity, Account?>()

    struct MarkersKey: Hashable, Sendable {
        let videoId: String
        let includeChapters: Bool
    }

    let markers = Joined<MarkersKey, Markers>()

    struct LyricsRequest: Hashable, Sendable {
        let track: LyricsRecording
        let excluding: Set<LyricsSource>
    }

    let songLyrics = Joined<LyricsRequest, Lyrics?>()
    let directLyrics = DirectLyrics()
    let plainLyrics = Joined<String, Lyrics?>()
    let lengths = Joined<String, (duration: Int?, lyrics: String??)>()
    private let durations = Mutex(LRUCache<String, Int>(limit: 256))

    func duration(for videoId: String) -> Int? {
        durations.withLock { $0.value(for: videoId) }
    }

    func rememberDuration(_ duration: Int?, for videoId: String) {
        guard let duration, duration > 0 else { return }
        durations.withLock { $0.set(duration, for: videoId) }
    }

    /// One lock for a whole radio rather than one per row
    func rememberDurations(of tracks: [Track]) {
        durations.withLock { cache in
            for track in tracks {
                if let duration = track.duration, duration > 0 { cache.set(duration, for: track.id) }
            }
        }
    }

    private typealias Rated = (rating: Rating, browseId: String??)
    private let activeVideoRadios = Mutex<[String: (key: String, callers: Int)]>([:])
    private let ratings = Joined<String, Rated>()
    private let lyricsTabs = Joined<String, String?>()
    private let androidLyrics = Joined<String, YTMusic.AndroidLyricsOutcome>()
    private let timed = Mutex(LRUCache<String, Lyrics?>(limit: 32))
    private let tabs = Mutex(LRUCache<String, (lyrics: String?, related: String?)>(limit: 256))

    static func localeKey(_ key: String, _ locale: ContentLocale) -> String {
        "\(locale.hl)|\(locale.gl ?? "")|\(key)"
    }

    /// Nil means uncached, .some(nil) means YouTube confirmed there's no tab
    func lyricsBrowseId(for videoId: String) -> String?? {
        tabs.withLock { $0.value(for: videoId).map(\.lyrics) }
    }

    func relatedBrowseId(for videoId: String) -> String?? {
        tabs.withLock { $0.value(for: videoId).map(\.related) }
    }

    func storeTabIds(lyrics: String?, related: String?, for videoId: String) {
        tabs.withLock { $0.set((lyrics, related), for: videoId) }
    }

    /// Keep the two tabs together, an answer without any tabs tells us nothing
    @discardableResult
    func storeTabIds(from next: JSON, for videoId: String) -> String?? {
        let tabs = Renderers.watchNextTabs(next)
        guard !tabs.isEmpty else { return nil }
        let lyrics = Renderers.tabBrowseId(in: tabs, pageType: Renderers.lyricsTab)
        let related = Renderers.tabBrowseId(in: tabs, pageType: Renderers.relatedTab)
        storeTabIds(lyrics: lyrics, related: related, for: videoId)
        return .some(lyrics)
    }

    func timedLyrics(for browseId: String) -> Lyrics?? {
        timed.withLock { $0.value(for: browseId) }
    }

    func storeTimedLyrics(_ lyrics: Lyrics?, for browseId: String) {
        timed.withLock { $0.set(lyrics, for: browseId) }
    }

    func coalesceRating(
        for videoId: String,
        fetch: @escaping @Sendable () async throws -> (rating: Rating, browseId: String??)
    ) async throws -> Rating {
        try await ratings.value(for: videoId, fetch).rating
    }

    func coalesceVideoRadio(
        for videoId: String, locale: ContentLocale,
        fetch: @escaping @Sendable () async throws -> [Track]
    ) async throws -> [Track] {
        let key = Self.localeKey(videoId, locale)
        activeVideoRadios.withLock { map in
            let callers = (map[videoId].flatMap { $0.key == key ? $0.callers : nil } ?? 0) + 1
            map[videoId] = (key, callers)
        }
        defer {
            activeVideoRadios.withLock { map in
                guard var entry = map[videoId], entry.key == key else { return }
                entry.callers -= 1
                if entry.callers <= 0 { map.removeValue(forKey: videoId) } else { map[videoId] = entry }
            }
        }
        return try await radios.value(for: key, fetch)
    }

    /// A rating, length or radio call on the way carries both tabs, a failed one still leaves us the public lookup
    func coalesceLyricsBrowseId(
        for videoId: String,
        fetch: @escaping @Sendable () async throws -> String?
    ) async throws -> String? {
        try await lyricsTabs.value(for: videoId) { [self] in
            if let cached = lyricsBrowseId(for: videoId) { return cached }
            if let rating = try? await ratings.runningValue(for: videoId), let id = rating.browseId { return id }
            if let detail = try? await lengths.runningValue(for: videoId), let id = detail.lyrics { return id }
            if let radioKey = activeVideoRadios.withLock({ $0[videoId]?.key }) {
                _ = try? await radios.runningValue(for: radioKey)
            }
            try Task.checkCancellation()
            if let cached = lyricsBrowseId(for: videoId) { return cached }
            return try await fetch()
        }
    }

    /// Only a definite answer from Android can rule out timed lyrics
    func coalesceAndroidLyrics(
        for browseId: String,
        fetch: @escaping @Sendable () async throws -> YTMusic.AndroidLyricsOutcome
    ) async throws -> YTMusic.AndroidLyricsOutcome {
        try await androidLyrics.value(for: browseId) { [self] in
            if let cached = timedLyrics(for: browseId) { return .resolved(cached) }
            let outcome = try await fetch()
            try Task.checkCancellation()
            if case .resolved(let lyrics) = outcome { storeTimedLyrics(lyrics, for: browseId) }
            return outcome
        }
    }
}
