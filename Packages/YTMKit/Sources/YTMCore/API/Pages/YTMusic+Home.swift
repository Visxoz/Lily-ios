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

    /// Signed in, the feed's first shelves with `more` fetching the rest; signed out, the charts.
    /// A dropped connection or an odd answer is asked again for a while, so a blip never brings on the saved feed;
    /// refusals and server errors are already asked again lower down.
    @concurrent
    func homePage() async throws -> Page {
        let start = ContinuousClock.now
        var attempt = 1
        while true {
            do {
                guard await auth.isSignedIn else { return try await publicHome() }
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

    @concurrent
    func homeShelves(token: String, pagesLeft: Int, locale: ContentLocale? = nil) async throws -> HomeFeed.Pages {
        let locale = locale ?? innerTube.currentLocale()
        let batch: HomeBatch
        if let prefetched = homePrefetch.take(token: token, locale: locale) {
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
        return sections.isEmpty ? nil : Page(sections: sections)
    }

    /// The visitor ID belongs to the account it was given to.
    public func forgetVisitorData() async {
        homePrefetch.clear()
        await innerTube.forgetVisitorData()
    }

    public func forgetSavedContentPages() {
        homePrefetch.clear()
        apiCache.clearAccountState()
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
        store.save(Page(sections: page.sections), to: .home)
    }

    private func personalHome() async throws -> Page {
        let locale = innerTube.currentLocale()
        var (held, next) = try HomeFeed.firstPage(try await homeFeed(continuation: nil, locale: locale), language: locale.hl)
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
                return Page(sections: [], more: .shelves(token: token, pagesLeft: pagesLeft, held: held))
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
            if Task.isCancelled {
                remaining?.cancel()
                throw CancellationError()
            }
            // Start the next wave before returning so continuations overlap with SwiftUI rendering page 1
            if let remaining {
                homePrefetch.store(remaining)
            } else {
                homePrefetch.store(startHomeBatch(token: next, pagesLeft: pagesLeft, locale: locale))
            }
            return Page(sections: sections, more: .shelves(token: next, pagesLeft: pagesLeft, held: held))
        }
        remaining?.cancel()
        return Page(sections: sections)
    }

    private func homeFeed(continuation token: String?, attempts: Int = HomeFeed.attempts, locale: ContentLocale) async throws -> JSON {
        var attempt = 1
        while true {
            do {
                if let token { return try await innerTube.continuation(token, fieldMask: FieldMasks.browse(authenticated: true), locale: locale) }
                return try await innerTube.browse("FEmusic_home", fieldMask: FieldMasks.browse(authenticated: true), locale: locale)
            } catch where HomeFeed.isRefusal(error) && attempt < attempts {
                try await Task.sleep(for: HomeFeed.retryDelay(after: attempt))
                attempt += 1
            }
        }
    }

    /// Single-wave signed-out Home from Explore and Charts, falling back individually if Explore omits a shelf
    private func publicHome() async throws -> Page {
        async let explore = exploreFeed()
        let charts = try await charts()
        let feed = await explore
        try Task.checkCancellation()
        var trending = feed.trending
        var albums = feed.albums
        var genres = feed.genres
        if feed.trending.isEmpty || feed.albums.isEmpty || feed.genres.isEmpty {
            async let fallbackTrending = feed.trending.isEmpty ? trendingTracks(charts) : []
            async let fallbackAlbums = feed.albums.isEmpty ? newReleaseAlbums() : []
            async let fallbackGenres = try? (feed.genres.isEmpty ? moodsAndGenres() : nil)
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
        return Page(sections: sections.compactMap(\.self))
    }

    /// From the trending playlist, as the chart lists come empty; none should it fail.
    private func trendingTracks(_ charts: Charts) async -> [Track] {
        guard let id = charts.trendingPlaylistId else { return charts.trendingTracks }
        return (try? await playlistTracks(id, limit: Self.trendingLimit, asOwner: false)) ?? []
    }
}
