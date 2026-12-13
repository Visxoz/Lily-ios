import Foundation
import Synchronization

/// Key for a filtered search chip page, scoped to the normalised query and content locale
struct SearchShelfKey: Hashable, Sendable {
    let query: String
    let kind: SearchKind
    let hl: String
    let gl: String?

    init(query: String, kind: SearchKind, locale: ContentLocale) {
        self.query = Self.normalise(query)
        self.kind = kind
        hl = locale.hl
        gl = locale.gl
    }

    static func normalise(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// Short-lived in-memory caches shared across YTMusic calls so repeat lookups cost no wire bytes
final class APICache: Sendable {
    static let searchShelfTTL: Duration = .seconds(5 * 60)

    private struct TimedPage: Sendable {
        let page: Page
        let at: ContinuousClock.Instant
    }

    private enum RatingShare: Sendable {
        case rating(Result<(rating: Rating, browseId: String??), any Error>)
        case notRunning
    }

    /// A rating is the signed-in account's, so a join never crosses an account change
    private struct RatingKey: Hashable, Sendable {
        let account: UInt64
        let videoId: String
    }

    private struct State: Sendable {
        /// Bumped by `clearAccountState`, so calls the old account started are not joined
        var account: UInt64 = 0
        /// Both tabs come from one `/next`, so they're kept and evicted together
        var tabIds = LRUCache<String, (lyrics: String?, related: String?)>(limit: 256)
        /// So flipping back to the Related tab or reopening Now Playing asks nothing
        var related = LRUCache<String, [Section]>(limit: 8)
        var timedLyrics = LRUCache<String, Lyrics?>(limit: 32)
        var credits = LRUCache<String, [Credit]>(limit: 64)
        var suggestions = LRUCache<String, [String]>(limit: 64)
        var searchShelves = LRUCache<SearchShelfKey, TimedPage>(limit: 32)
    }

    private let state = Mutex(State())
    private let ratingInFlight = Joined<RatingKey, RatingShare>()
    private let lyricsBrowseIdInFlight = Joined<String, String?>()
    private let androidLyricsInFlight = Joined<String, YTMusic.AndroidLyricsOutcome>()
    private let relatedInFlight = Joined<String, [Section]>()
    private let suggestionsInFlight = Joined<String, [String]>()
    private let aiTagInFlight = Joined<String, Bool>()

    /// Nil means uncached, `.some(nil)` means YouTube confirmed the song has no lyrics tab
    func lyricsBrowseId(for videoId: String) -> String?? {
        // `map`, not `?.`, which would flatten a miss into `.some(nil)`
        state.withLock { $0.tabIds.value(for: videoId).map(\.lyrics) }
    }

    /// Nil means uncached, `.some(nil)` means YouTube confirmed the song has no Related tab
    func relatedBrowseId(for videoId: String) -> String?? {
        state.withLock { $0.tabIds.value(for: videoId).map(\.related) }
    }

    func storeTabIds(lyrics: String?, related: String?, for videoId: String) {
        state.withLock { $0.tabIds.set((lyrics, related), for: videoId) }
    }

    /// Keyed by locale too, so a fetch that lands after a locale change never serves the old language
    func related(for browseId: String, locale: ContentLocale) -> [Section]? {
        state.withLock { $0.related.value(for: Self.localeKey(browseId, locale)) }
    }

    func storeRelated(_ sections: [Section], for browseId: String, locale: ContentLocale) {
        state.withLock { $0.related.set(sections, for: Self.localeKey(browseId, locale)) }
    }

    /// Nil means uncached, `.some(nil)` means YouTube answered with no lyrics available
    func timedLyrics(for browseId: String) -> Lyrics?? {
        state.withLock { $0.timedLyrics.value(for: browseId) }
    }

    func storeTimedLyrics(_ lyrics: Lyrics?, for browseId: String) {
        state.withLock { $0.timedLyrics.set(lyrics, for: browseId) }
    }

    func credits(for videoId: String, language: String) -> [Credit]? {
        state.withLock { $0.credits.value(for: "\(language)|\(videoId)") }
    }

    func storeCredits(_ list: [Credit], for videoId: String, language: String) {
        state.withLock { $0.credits.set(list, for: "\(language)|\(videoId)") }
    }

    func suggestions(for query: String, locale: ContentLocale) -> [String]? {
        state.withLock { $0.suggestions.value(for: Self.localeKey(SearchShelfKey.normalise(query), locale)) }
    }

    func storeSuggestions(_ list: [String], for query: String, locale: ContentLocale) {
        state.withLock { $0.suggestions.set(list, for: Self.localeKey(SearchShelfKey.normalise(query), locale)) }
    }

    func searchShelf(
        query: String, kind: SearchKind, locale: ContentLocale, now: ContinuousClock.Instant = .now
    ) -> Page? {
        let key = SearchShelfKey(query: query, kind: kind, locale: locale)
        return state.withLock { state in
            guard let entry = state.searchShelves.value(for: key) else { return nil }
            guard entry.at.duration(to: now) < Self.searchShelfTTL else {
                state.searchShelves.remove(key)
                return nil
            }
            return entry.page
        }
    }

    func storeSearchShelf(
        _ page: Page, query: String, kind: SearchKind, locale: ContentLocale, now: ContinuousClock.Instant = .now
    ) {
        let key = SearchShelfKey(query: query, kind: kind, locale: locale)
        state.withLock { $0.searchShelves.set(TimedPage(page: page, at: now), for: key) }
    }

    /// Shares one authenticated `/next` rating call per video and lets concurrent lyrics lookups harvest its browse ID
    func coalesceRating(
        for videoId: String,
        fetch: @escaping @Sendable () async throws -> (rating: Rating, browseId: String??)
    ) async throws -> Rating {
        while true {
            try Task.checkCancellation()
            let shared = try await ratingInFlight.value(for: ratingKey(videoId)) {
                do {
                    return .rating(.success(try await fetch()))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    return .rating(.failure(error))
                }
            }
            switch shared {
            case .rating(let result):
                return try result.get().rating
            case .notRunning:
                // A lyrics probe ran right ahead of us and exited at once, retry to start the rating call
                continue
            }
        }
    }

    /// Joins an in-flight rating or lyrics `/next` for `videoId`, falling back to `fetch` if rating fails or lacks tabs
    func coalesceLyricsBrowseId(
        for videoId: String,
        fetch: @escaping @Sendable () async throws -> String?
    ) async throws -> String? {
        try await lyricsBrowseIdInFlight.value(for: videoId) { [self] in
            if let cached = self.lyricsBrowseId(for: videoId) {
                return cached
            }
            // Join an in-flight rating `/next` when one is already running, never starting one
            let shared = try? await self.ratingInFlight.value(for: self.ratingKey(videoId)) { .notRunning }
            if case .rating(.success(let outcome)) = shared, let browseId = outcome.browseId {
                return browseId
            }
            try Task.checkCancellation()
            if let cached = self.lyricsBrowseId(for: videoId) {
                return cached
            }
            return try await fetch()
        }
    }

    /// Coalesces concurrent `ANDROID_MUSIC /browse` calls for the same lyrics browse ID
    func coalesceAndroidLyrics(
        for browseId: String,
        fetch: @escaping @Sendable () async throws -> YTMusic.AndroidLyricsOutcome
    ) async throws -> YTMusic.AndroidLyricsOutcome {
        try await androidLyricsInFlight.value(for: browseId) { [self] in
            if let cached = self.timedLyrics(for: browseId) {
                return .resolved(cached)
            }
            let outcome = try await fetch()
            if case .resolved(let lyrics) = outcome {
                self.storeTimedLyrics(lyrics, for: browseId)
            }
            return outcome
        }
    }

    /// Coalesces concurrent Related-tab `/browse` calls for the same browse ID and locale
    func coalesceRelated(
        for browseId: String, locale: ContentLocale,
        fetch: @escaping @Sendable () async throws -> [Section]
    ) async throws -> [Section] {
        let key = Self.localeKey(browseId, locale)
        return try await relatedInFlight.value(for: key) { [self] in
            if let cached = self.related(for: browseId, locale: locale) {
                return cached
            }
            let sections = try await fetch()
            self.storeRelated(sections, for: browseId, locale: locale)
            return sections
        }
    }

    /// Coalesces concurrent search suggestion calls for the same normalised query and locale
    func coalesceSuggestions(
        for query: String, locale: ContentLocale,
        fetch: @escaping @Sendable () async throws -> [String]
    ) async throws -> [String] {
        let key = Self.localeKey(SearchShelfKey.normalise(query), locale)
        return try await suggestionsInFlight.value(for: key) { [self] in
            if let cached = self.suggestions(for: query, locale: locale) {
                return cached
            }
            let result = try await fetch()
            self.storeSuggestions(result, for: query, locale: locale)
            return result
        }
    }

    /// Coalesces concurrent AI-label `/next` checks for the same video without caching past the call
    func coalesceAITag(
        for videoId: String,
        fetch: @escaping @Sendable () async throws -> Bool
    ) async throws -> Bool {
        try await aiTagInFlight.value(for: videoId, fetch)
    }

    /// Drops cached API answers synchronously when locale or account changes
    func clearAccountState() {
        state.withLock { $0 = State(account: $0.account &+ 1) }
    }

    private func ratingKey(_ videoId: String) -> RatingKey {
        RatingKey(account: state.withLock { $0.account }, videoId: videoId)
    }

    private static func localeKey(_ key: String, _ locale: ContentLocale) -> String {
        "\(locale.hl)|\(locale.gl ?? "")|\(key)"
    }
}
