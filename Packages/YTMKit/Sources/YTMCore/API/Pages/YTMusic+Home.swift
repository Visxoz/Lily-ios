import Foundation

extension YTMusic {
    private static let homeGenres = 12
    private static let trendingLimit = 10

    /// Signed-in Home's shelves in order, each with its layout (nil for songs), so the app can draw them ahead.
    public static let homeShelves: [(title: String, layout: CardLayout?)] = HomeFeed.shelfOrder.map { title in
        switch title {
        case HomeFeed.speedDialTitle: (title, .speedDial)
        case _ where HomeFeed.songShelves.contains(title): (title, nil)
        default: (title, .carousel)
        }
    }

    /// Signed in, the feed's first shelves with `more` fetching the rest, or mood chip `mood`'s, signed out, the charts.
    /// A blip is asked again for a while so it never brings on the saved feed, which a mood's failure never does.
    @concurrent
    func homePage(mood: String? = nil, reload: Bool = false) async throws -> Page {
        if let mood, await auth.isSignedIn { return try await moodHome(mood) }
        let start = ContinuousClock.now
        var attempt = 1
        while true {
            do {
                guard await auth.isSignedIn else { return try await publicHome(reload: reload) }
                return try await personalHome()
            } catch where HomeFeed.asksAgain(after: error, attempt: attempt, elapsed: start.duration(to: .now)) {
                try await Task.sleep(for: .seconds(attempt))
                attempt += 1
            }
        }
    }

    /// For a feed YouTube kept refusing: the last saved feed, else the charts. Never kept as Home, so the next visit
    /// asks for the feed again.
    @concurrent
    public func homeStandIn() async -> Page? {
        if let saved = await savedHome() { return saved }
        return try? await publicHome()
    }

    /// A mood's pages never touch Home's prefetch, so they never evict its batches.
    @concurrent
    func homeShelves(token: String, pagesLeft: Int, locale: ContentLocale? = nil, mood: Bool = false) async throws -> HomeFeed.Pages {
        let locale = locale ?? innerTube.currentLocale()
        let batch: HomeBatch
        if !mood, let prefetched = homePrefetch.take(token: token, locale: locale) {
            batch = prefetched
        } else {
            try Task.checkCancellation()
            batch = startHomeBatch(token: token, pagesLeft: pagesLeft, locale: locale)
        }
        let fetch = homePageFetch(locale: locale)
        let result = try await withTaskCancellationHandler {
            try await batch.read(retry: fetch)
        } onCancel: {
            batch.cancel()
        }
        try Task.checkCancellation()
        return result.pages
    }

    private func startHomeBatch(token: String, pagesLeft: Int, locale: ContentLocale) -> HomeBatch {
        let tokens = pagesLeft == HomeFeed.continuations ? HomeFeed.laterTokens(token) ?? [token] : [token]
        return HomeBatch.start(tokens: tokens, locale: locale, fetch: homePageFetch(locale: locale))
    }

    private func homePageFetch(locale: ContentLocale) -> HomeBatch.Fetch {
        { token, attempts in
            HomeFeed.nextPage(try await self.homeFeed(continuation: token, attempts: attempts, locale: locale), language: locale.hl)
        }
    }

    /// Arranged as a fresh one is, since one saved by an earlier version may hold other shelves or another order.
    @concurrent
    private func savedHome() async -> Page? {
        guard let saved = store.load(Page.self, from: .home) else { return nil }
        let sections = HomeFeed.arranged(saved.sections)
        return sections.isEmpty ? nil : Page(sections: sections, chips: saved.chips)
    }

    /// The visitor ID belongs to the account it was given to.
    public func forgetVisitorData() async {
        homePrefetch.clear()
        await innerTube.forgetVisitorData()
    }

    public func forgetSavedContentPages() {
        homePrefetch.clear()
        clearAccountState()
        PlayTrackings.shared.withLock { $0.clear() }
        store.remove(.home)
        store.remove(.library)
        pages.removeAll()
    }

    public func forgetSavedPages() {
        forgetSavedContentPages()
        store.remove(.radar)
    }

    /// Only once whole: a first page alone would stand in later as a shorter, different feed.
    public func saveHome(_ page: Page) {
        store.save(Page(sections: page.sections, chips: page.chips), to: .home)
    }

    /// Never uses or evicts Home's prefetch, and is never saved as Home.
    private func moodHome(_ params: String) async throws -> Page {
        let locale = innerTube.currentLocale()
        let first = try await homeFeed(continuation: nil, mood: params, locale: locale)
        var (sections, next) = try HomeFeed.firstPage(first, language: locale.hl)
        var pagesLeft = HomeFeed.continuations
        while sections.isEmpty, let token = next, pagesLeft > 0 {
            let pages = try await homeShelves(token: token, pagesLeft: pagesLeft, locale: locale, mood: true)
            (sections, next) = (pages.sections, pages.next)
            pagesLeft -= pages.pages
        }
        // Stale params send nothing back, which would sit cached as a blank mood
        guard !sections.isEmpty else { throw YTMError(.parse, String(localized: "YouTube sent an empty Home feed.")) }
        return HomeFeed.mood((sections, next), pagesLeft: pagesLeft)
    }

    /// The next pages of a mood chip's feed.
    func moodShelves(token: String, pagesLeft: Int) async throws -> Page {
        let pages = try await homeShelves(token: token, pagesLeft: pagesLeft, mood: true)
        return HomeFeed.mood((pages.sections, pages.next), pagesLeft: pagesLeft - pages.pages)
    }

    private func personalHome() async throws -> Page {
        let cache = apiCache
        let locale = innerTube.currentLocale()
        let first = try await homeFeed(continuation: nil, locale: locale)
        let chips = HomeFeed.chips(first)
        var (held, next) = try HomeFeed.firstPage(first, language: locale.hl)
        var pagesLeft = HomeFeed.continuations
        var sections = HomeFeed.release(&held, after: [], done: next == nil)
        var remaining: HomeBatch?
        while sections.isEmpty, let token = next, pagesLeft > 0 {
            let batch = startHomeBatch(token: token, pagesLeft: pagesLeft, locale: locale)
            let baseHeld = held
            let currentPagesLeft = pagesLeft
            let page: HomeFeed.Pages
            do {
                let result = try await withTaskCancellationHandler {
                    try await batch.read(stopWhen: { arrived, batchNext, read in
                        var probe = baseHeld + arrived
                        let done = batchNext == nil || currentPagesLeft <= read
                        return !HomeFeed.release(&probe, after: [], done: done).isEmpty
                    })
                } onCancel: {
                    batch.cancel()
                }
                (page, remaining) = (result.pages, result.remaining)
            } catch {
                try Task.checkCancellation()
                guard !held.isEmpty else { throw error }
                return Page(sections: [], more: .shelves(token: token, pagesLeft: pagesLeft, held: held), chips: chips)
            }
            held += page.sections
            next = page.next
            pagesLeft -= page.pages
            sections = HomeFeed.release(&held, after: [], done: next == nil || pagesLeft <= 0)
            if sections.isEmpty {
                remaining?.cancel()
                remaining = nil
            }
        }
        guard !sections.isEmpty else {
            remaining?.cancel()
            throw YTMError(.parse, String(localized: "YouTube sent an empty Home feed."))
        }
        if let next, pagesLeft > 0, !HomeFeed.isComplete(sections) {
            guard !Task.isCancelled, apiCache === cache, innerTube.currentLocale() == locale else {
                remaining?.cancel()
                throw CancellationError()
            }
            // Start the next wave before returning so continuations overlap with SwiftUI rendering page 1
            if let remaining {
                homePrefetch.store(remaining)
            } else {
                homePrefetch.store(startHomeBatch(token: next, pagesLeft: pagesLeft, locale: locale))
            }
            return Page(sections: sections, more: .shelves(token: next, pagesLeft: pagesLeft, held: held), chips: chips)
        }
        remaining?.cancel()
        return Page(sections: sections, chips: chips)
    }

    /// The page `token` names, else the first page, through mood chip `mood` if any.
    private func homeFeed(
        continuation token: String?, mood: String? = nil, attempts: Int = HomeFeed.attempts, locale: ContentLocale
    ) async throws -> JSON {
        // Only plain Home's first page lists the chips worth reading
        let firstMask = mood == nil ? FieldMasks.homeFeed : FieldMasks.browse(authenticated: true)
        var attempt = 1
        while true {
            do {
                if let token { return try await innerTube.continuation(token, fieldMask: FieldMasks.homeContinuation, locale: locale) }
                return try await innerTube.browse("FEmusic_home", params: mood, fieldMask: firstMask, locale: locale)
            } catch where HomeFeed.isRefusal(error) && attempt < attempts {
                try await Task.sleep(for: HomeFeed.retryDelay(after: attempt))
                attempt += 1
            }
        }
    }

    /// A signed-out launch can skip both requests while the charts are fresh.
    @concurrent
    public func savedPublicHome(maxAge: TimeInterval) async -> (page: Page, fetchedAt: Date)? {
        let locale = innerTube.currentLocale()
        let cache = apiCache
        let saved = await pages.publicHome(for: locale, maxAge: maxAge)
        guard !Task.isCancelled, apiCache === cache, innerTube.currentLocale() == locale else { return nil }
        return saved
    }

    /// Single-wave signed-out Home from Explore and Charts, falling back individually if Explore omits a shelf
    private func publicHome(reload: Bool = false) async throws -> Page {
        let cache = apiCache
        let locale = innerTube.currentLocale()
        async let explore = exploreFeed(locale: locale)
        let charts = try await Charts(chartShelves(locale: locale, reload: reload).sections)
        let feed = await explore
        try Task.checkCancellation()
        var trending = feed.trending
        var albums = feed.albums
        var genres = feed.genres
        if feed.trending.isEmpty || feed.albums.isEmpty || feed.genres.isEmpty {
            async let fallbackTrending = feed.trending.isEmpty ? trendingTracks(charts, locale: locale) : []
            async let fallbackAlbums = feed.albums.isEmpty ? newReleaseAlbums(locale: locale) : []
            async let fallbackGenres = try? (feed.genres.isEmpty ? moodsAndGenres(locale: locale) : nil)
            if feed.trending.isEmpty { trending = await fallbackTrending }
            if feed.albums.isEmpty { albums = await fallbackAlbums }
            if feed.genres.isEmpty { genres = await fallbackGenres?.all ?? [] }
        }
        try Task.checkCancellation()
        let sections: [Section?] = [
            .tracks(String(localized: "Trending"), Array(trending.prefix(Self.trendingLimit)), mode: .section),
            .cards(String(localized: "New releases"), Array(albums.prefix(Self.shelfLimit)), layout: .carousel),
            .cards(String(localized: "Top artists"), Array(charts.artists.prefix(Self.shelfLimit)), layout: .carousel),
            .cards(String(localized: "Browse moods & genres"), Array(genres.prefix(Self.homeGenres)), layout: .chips),
        ]
        let page = Page(sections: sections.compactMap(\.self))
        if page.sections.count == sections.count, apiCache === cache, innerTube.currentLocale() == locale {
            pages.savePublicHome(page, for: locale)
        }
        return page
    }

    /// From the trending playlist, as the chart lists come empty; none should it fail.
    private func trendingTracks(_ charts: Charts, locale: ContentLocale) async -> [Track] {
        guard let id = charts.trendingPlaylistId else { return charts.trendingTracks }
        return (try? await playlistTracks(id, limit: Self.trendingLimit, asOwner: false, locale: locale)) ?? []
    }
}
