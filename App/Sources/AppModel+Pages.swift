import Foundation
import os
import UIKit
import YTMCore

struct CachedPage {
    var page: Page
    /// Wall-clock time when the page was fetched from YouTube, preserved across disk reloads
    var fetchedAt: Date
    /// Monotonic stamp bumped on every cache insert or edit, so screens detect newer copies
    var version: UInt64
    /// Stays the same as batches arrive, changes on a fresh load or edit
    var firstVersion: UInt64
    /// Monotonic access stamp for true LRU eviction without resetting `fetchedAt`
    var accessedAt: ContinuousClock.Instant
    /// The page as last sorted, so a long list opened again needn't be
    var arranged: PageModel.Arranged?

    func isFresh(for route: Route, now: Date = .now) -> Bool {
        let ttl = AppModel.freshFor(route)
        guard ttl > 0 else { return false }
        let age = now.timeIntervalSince(fetchedAt)
        return age >= 0 && age < ttl
    }
}

private nonisolated struct SavedHomeLocale: Decodable, Sendable {
    var contentLanguage: String?
    var contentRegion: String?
}

extension AppModel {
    static let pageCacheSize = 36
    /// Earlier builds' Home key, now for every saved page, so Home saved by them in the same locale still serves
    private nonisolated static let savedPagesLocaleKey = "Lily.homeCacheLocale"
    private nonisolated static let savedPagesPrefsSetKey = "Lily.homeCachePrefsSet"
    private nonisolated static let savedPagesLangKey = "Lily.homeCacheLang"
    private nonisolated static let savedPagesRegionKey = "Lily.homeCacheRegion"
    static let pageLog = Logger(subsystem: "Lily", category: "pages")

    /// Per-route cache lifetimes in seconds, pulled from disk without hitting the wire while fresh
    nonisolated static func freshFor(_ route: Route) -> TimeInterval {
        switch route {
        case _ where route.isUpload: 30 * 60
        case .album: 7 * 86_400
        case .artist, .genre, .moodsAndGenres, .browse: 12 * 3_600
        case .explore, .charts, .newReleases: 2 * 3_600
        case .home, .homeMood, .library, .libraryPlaylists, .libraryAlbums, .libraryArtists, .librarySongs,
             .libraryPodcasts, .libraryUploads, .libraryUploadedAlbums, .libraryUploadedArtists,
             .playlist, .podcast: 30 * 60
        case .search: 15 * 60
        case .history, .downloads, .replay, .releaseRadar, .yourFiles, .folder, .localPlaylist: 0
        }
    }

    func nextPageVersion() -> UInt64 {
        pageVersion &+= 1
        return pageVersion
    }

    /// The cached copy of `route`, an expired one too, which shows while it reloads. One left half-loaded is none
    /// once expired, as its continuation has expired too.
    func keptPage(_ route: Route) -> CachedPage? {
        guard var kept = pageCache[route], kept.isFresh(for: route) || kept.page.more == nil else { return nil }
        kept.accessedAt = .now
        pageCache[route] = kept
        return kept
    }

    /// Short-lived History copy, valid while no new play or history edit happened within 60 s
    static let historyCacheTTL: Duration = .seconds(60)
    private static let librarySongsPreviewLimit = 10

    private func hasPendingEdits(touching route: Route) -> Bool {
        heldEdits.values.contains(where: { $0.routes.contains(route) })
            || editSends.values.contains(where: { $0.routes.contains(route) })
    }

    func cachedHistory() -> Page? {
        guard let cached = historyCache,
              cached.presentations == player.presentations,
              cached.plays == player.historyPlays,
              cached.edits == (pageEdits[.history] ?? 0),
              cached.fetchedAt.duration(to: .now) < Self.historyCacheTTL,
              !hasPendingEdits(touching: .history)
        else { return nil }
        return cached.page
    }

    /// Fetched behind Home at launch, so History's first visit opens on YouTube's list, a failure left for that visit
    func warmHistory() async {
        await settings.load()
        guard isSignedIn, settings.value.youtubeHistory, !skipsPrefetch else { return }
        _ = try? await fetchPage(.history)
    }

    /// History keeps a short in-memory copy across rapid tab switches, other pages cache by route TTL.
    /// Leaving the screen doesn't cancel the request, so the page still lands in the cache.
    func fetchPage(_ route: Route, reload: Bool = false) async throws -> Page {
        if route == .history, !reload, let cached = cachedHistory() { return cached }
        // A load under way may predate what a held or sending edit took off it
        if let load = pageLoads[route], !hasPendingEdits(touching: route) {
            return try await load.value
        }
        let generation = pageGeneration
        let load = Task<Page, any Error> { [api] in
            await self.sendHeldEdits(touching: route)
            // Counted after the sends, as an edit they settled is already in the cache and comes before this fetch
            let edits = self.pageEdits[route]
            let presentations = self.player.presentations
            let plays = self.player.historyPlays
            let page: Page
            let savedAt: Date?
            do {
                if route == .home, !reload {
                    (page, savedAt) = try await self.loadHome()
                } else {
                    let options = await self.libraryFetchOptions()
                    page = try await api.page(
                        route, sorts: options.sorts, includePodcasts: options.includePodcasts, reload: reload, deferSearchShelves: true
                    )
                    savedAt = nil
                }
            } catch {
                if !Task.isCancelled, let local = self.player.downloads.page(for: route) { return local }
                // An emptied history, so its copies would bring the old rows back
                if route == .history, (error as? YTMError)?.kind == .notFound, generation == self.pageGeneration {
                    self.historyCache = nil
                    api.pages.remove(route)
                }
                throw error
            }
            // Edited meanwhile, as Library is by a rename, the copy fetched is older than the edit: the cached one,
            // edited alike, stands instead, and with none it is left uncached.
            if edits != self.pageEdits[route] { return self.pageCache[route]?.page ?? page }
            if generation == self.pageGeneration {
                if route == .history {
                    // Saved for the next launch's first visit, unless these rows already are and no edit dropped them
                    let saved = self.historyCache.map { $0.edits == edits ?? 0 && $0.page.kept == page.kept } ?? false
                    if !saved { api.pages.save(page, for: route) }
                    self.historyCache = (page, presentations, plays, edits ?? 0, .now)
                } else {
                    if let savedAt {
                        self.admit(page, for: route, fetchedAt: savedAt)
                    } else {
                        self.cache(page, for: route)
                    }
                    if route == .home { self.prefetchHomeArt(page) }
                }
            }
            return page
        }
        pageLoads[route] = load
        // A newer load may have taken its place
        defer { if pageLoads[route] == load { pageLoads[route] = nil } }
        return try await load.value
    }

    /// True when a scroll-paged route still has batches needed for playlist edits, oldest-first show sort or local song sort
    func needsFullPage(for route: Route, page: Page) -> Bool {
        guard page.more != nil else { return false }
        if case .playlist = route, page.header?.editable == true { return true }
        return sortsLocally(route, page: page)
    }

    /// The order chosen for a playlist's or album's songs, nil for its own
    func listSort(on route: Route) -> ListSort? {
        guard let id = route.listID else { return nil }
        return listSortByID[id]
    }

    /// True when the phone rather than YouTube orders the list, so batches still to come can't simply follow it
    func sortsLocally(_ route: Route, page: Page) -> Bool {
        switch route {
        case .podcast(let show):
            let shows = settings.isLoaded ? settings.value.oldestFirstShows : oldestFirstShows
            return shows.contains(show) && page.sortsOldestFirst
        case .librarySongs:
            let sorts = settings.isLoaded ? settings.value.librarySorts : librarySorts
            let reversed = settings.isLoaded ? settings.value.libraryReversed : libraryReversed
            let sort = sorts[.songs, default: .added]
            return reversed.contains(.songs) || sort != .added && !LibraryList.songs.sortedByYouTube(sort)
        case _ where route.listID != nil:
            return listSort(on: route) != nil
        default:
            return false
        }
    }

    /// The expired page refreshed whole, as only a whole one is kept once expired, so a list never shrinks under the
    /// reader, nil on failure, kept unless forgotten or edited meanwhile
    func refreshPage(_ route: Route, since version: UInt64) async -> Page? {
        if let refresh = pageRefreshes[route] { return await refresh.value }
        let generation = pageGeneration
        let refresh = Task<Page?, Never> { [api] in
            defer { if generation == self.pageGeneration { self.pageRefreshes[route] = nil } }
            await self.sendHeldEdits(touching: route)
            // Counted after the sends, as an edit they settled is already in the cache and comes before this fetch
            let (edits, revision) = (self.pageEdits[route], self.libraryRevisions[route])
            let wasWhole = self.pageCache[route]?.page.more == nil
            var fresh: Page
            do {
                let options = await self.libraryFetchOptions()
                var page = try await api.page(
                    route, sorts: options.sorts, includePodcasts: options.includePodcasts, reload: true, deferSearchShelves: true
                )
                // Keep already-whole expired pages whole so a long list never shrinks under the reader
                let deferredSearch = if case .searchShelves? = page.more { true } else { false }
                let keepWhole = wasWhole && !deferredSearch
                if keepWhole || !route.pagesOnScroll || self.needsFullPage(for: route, page: page) {
                    while page.more != nil {
                        let step = try await api.loadStep(page)
                        guard step.whole else { throw YTMError(.network, "Part of the page couldn't be loaded.") }
                        page = step.page
                    }
                }
                fresh = page
            } catch {
                // Cancelled, the account changed, which is no failure.
                guard !Task.isCancelled else { return nil }
                Self.pageLog.warning("could not refresh the page: \(sentence(for: error), privacy: .public)")
                return self.player.downloads.online == false ? self.player.downloads.page(for: route) : nil
            }
            guard generation == self.pageGeneration, let entry = self.pageCache[route], edits == self.pageEdits[route]
            else { return nil }
            if revision != self.libraryRevisions[route] { fresh = fresh.keepingLibraryState(of: entry.page) }
            if entry.version == version { self.cache(fresh, for: route) }
            return fresh
        }
        pageRefreshes[route] = refresh
        return await refresh.value
    }

    /// Read once the settings are, so Library never loads in the default order or fetches hidden podcasts
    private func libraryFetchOptions() async -> (sorts: [LibraryList: LibrarySort], includePodcasts: Bool) {
        await settings.load()
        return (settings.value.librarySorts, !settings.value.hidesPodcasts)
    }

    /// Library and the lists YouTube now sends in another order, but a whole list going A to Z, which the phone sorts alike
    func refetched(from old: [LibraryList: LibrarySort], to new: [LibraryList: LibrarySort]) -> [Route] {
        let lists = LibraryList.allCases.filter { $0.sortedByYouTube(old[$0, default: .added]) != $0.sortedByYouTube(new[$0, default: .added]) }
        guard !lists.isEmpty else { return [] }
        // Library's previews still need YouTube's order
        return [.library] + lists.filter { new[$0] != .title || pageCache[$0.route].map { $0.page.more != nil } ?? true }.map(\.route)
    }

    /// Drops the pages and saved Library in the old order, and loads under way, so none is shared or cached
    func reorder(from old: [LibraryList: LibrarySort], to new: [LibraryList: LibrarySort]) {
        let routes = refetched(from: old, to: new)
        guard !routes.isEmpty else { return }
        for route in routes {
            forget(route)
            pageEdits[route, default: 0] += 1
            pageLoads[route] = nil
        }
    }

    /// The saved copy too, as a forgotten page has changed
    func forget(_ route: Route) {
        pageCache[route] = nil
        if route == .library { api.forgetSavedLibrary() }
        if route.sortsLibrary || route.listsUploads || route.listsUploadedSongs { forgetLibrarySearches() }
        api.pages.remove(route)
    }

    /// A page deleted on YouTube, out of every tab's pages so it is left should it be on screen and Back never lands on it
    func leave(_ route: Route) {
        forget(route)
        for tab in AppTab.allCases {
            let stack = navigation(for: tab)
            let kept = Route.forgetting(route, in: stack.routes)
            if kept != stack.routes { stack.routes = kept }
        }
    }

    /// After an edit, so the saved copy matches the cache
    func resave(_ route: Route) {
        if let kept = pageCache[route], kept.page.more == nil {
            api.pages.save(kept.page, for: route, fetchedAt: kept.fetchedAt)
        } else {
            api.pages.remove(route)
        }
    }

    /// A library search lists what the library held when it ran, so goes with any library list
    func forgetLibrarySearches() {
        for route in pageCache.keys where route.isLibrarySearch { pageCache[route] = nil }
    }

    /// After the player changed the account's library by rating a song, forgets the affected lists including Library
    func libraryChanged() {
        for route in [Route.library, .likedSongs, .libraryPlaylists] { forget(route) }
        // A like changes the song's library state, so drop stale tokens until the next lookup answers
        songLibraryAt = nil
        if songLibrary != nil { songLibrary = nil }
        librarySongsChanged()
    }

    /// After a song joined or left the library, forgets Library Songs and patches Library's Songs preview when possible
    func librarySongsChanged(track: Track? = nil, added: Bool = false) {
        forget(.librarySongs)
        // Marked only, the next read after a follow or saved album takes the songs again
        songsAsked += 1
        FileStore.shared.remove(.libraryArtists)
        guard let track, pageCache[.library] != nil else { return }
        guard librarySorts[.songs, default: .added] == .added else {
            forget(.library)
            return
        }
        var needsForget = false
        let updated: Void? = editPage(.library, shown: nil, renewing: false) { page -> Void? in
            for index in page.sections.indices {
                guard case .tracks(var section) = page.sections[index],
                      LibraryList(page.sections[index], on: .library) == .songs
                else { continue }
                if added {
                    section.tracks.removeAll { $0.id == track.id }
                    section.tracks.insert(track, at: 0)
                    if section.tracks.count > Self.librarySongsPreviewLimit {
                        section.tracks.removeLast(section.tracks.count - Self.librarySongsPreviewLimit)
                        section.more = .librarySongs
                    }
                    page.sections[index] = .tracks(section)
                    return ()
                }
                let before = section.tracks.count
                section.tracks.removeAll { $0.id == track.id }
                guard section.tracks.count != before else { return nil }
                if section.tracks.isEmpty {
                    if section.more == nil {
                        page.sections.remove(at: index)
                        return ()
                    }
                    needsForget = true
                    return nil
                }
                page.sections[index] = .tracks(section)
                return ()
            }
            if added, let section = Section.tracks(String(localized: "Songs"), [track], mode: .section) {
                page.sections.append(section)
                return ()
            }
            return nil
        }
        if updated != nil {
            // Wake a mounted Library screen so it adopts the patched Songs preview
            playlistsAdded += 1
        } else if needsForget {
            forget(.library)
        }
    }

    /// Stands in while YouTube keeps refusing the feed, read off the main actor, nil signed out
    func homeStandIn() async -> Page? {
        guard isSignedIn else { return nil }
        return await api.homeStandIn()
    }

    /// Last run's Library with its real save time, served without hitting the wire while fresh
    func seedLibrary() async {
        let generation = pageGeneration
        async let savedPage = api.savedLibrary()
        async let modified = offMain { FileStore.shared.modifiedAt(.library) ?? .distantPast }
        let (page, fetchedAt) = await (savedPage, modified)
        guard let page, generation == pageGeneration, pageCache[.library] == nil else { return }
        admit(page, for: .library, fetchedAt: fetchedAt)
    }

    /// The saved page with its real save time, served without hitting the wire while fresh
    func seedSaved(_ route: Route) async {
        // Offline a download shows the phone's page instead, listing only what plays
        guard api.pages.keeps(route), player.downloads.online != false || player.downloads.page(for: route) == nil else { return }
        let generation = pageGeneration
        let edits = pageEdits[route]
        guard let saved = await api.pages.loadTimed(route), generation == pageGeneration, keptPage(route) == nil,
              edits == pageEdits[route]
        else { return }
        var stripped = route.isUpload
        if !stripped, isSignedIn, case .playlist(let id) = route, id.hasPrefix("PL"), saved.page.header?.saved == nil {
            stripped = true
        }
        // Stripped disk copies lack edit and delete tokens, so admit them expired to refresh live
        admit(saved.page, for: route, fetchedAt: stripped ? .distantPast : saved.fetchedAt)
    }

    /// Launch and the first visit share the same load, even if another tab opened first.
    private func loadHome() async throws -> (page: Page, savedAt: Date?) {
        try await GoogleAuth.waitForUnlock()
        let signedIn = await api.auth.isSignedIn
        let cached = if signedIn {
            await Self.freshSavedHome()
        } else {
            await api.savedPublicHome(maxAge: Self.freshFor(.home))
        }
        try Task.checkCancellation()
        if let cached { return (cached.page, cached.fetchedAt) }
        let warming = !player.savingPower && UIApplication.shared.applicationState != .background
            ? Task { await YTMusic.preconnect(signedIn: signedIn) }
            : nil
        defer { warming?.cancel() }
        return (try await api.page(.home), nil)
    }

    /// Returns disk-cached Home when within its TTL and matching the current locale, avoiding a launch network request
    @concurrent
    private nonisolated static func freshSavedHome() async -> (page: Page, fetchedAt: Date)? {
        guard let modified = FileStore.shared.modifiedAt(.home) else { return nil }
        let age = Date.now.timeIntervalSince(modified)
        guard age >= 0, age < freshFor(.home) else { return nil }
        let defaults = UserDefaults.standard
        let current: String
        if defaults.bool(forKey: savedPagesPrefsSetKey) {
            current = pagesLocale(language: defaults.string(forKey: savedPagesLangKey), region: defaults.string(forKey: savedPagesRegionKey))
        } else {
            let locale = FileStore.shared.load(SavedHomeLocale.self, from: .settings)
            current = pagesLocale(language: locale?.contentLanguage, region: locale?.contentRegion)
        }
        guard defaults.string(forKey: savedPagesLocaleKey) == current else { return nil }
        guard let saved = FileStore.shared.load(Page.self, from: .home), !saved.sections.isEmpty, saved.more == nil else { return nil }
        return (saved, modified)
    }

    /// Drops the pages saved in another locale, as after a device language change between launches, answering whether
    /// it did, with none recorded yet the locale is only recorded
    func dropSavedPagesOfOtherLocale(language: String?, region: String?) -> Bool {
        let defaults = UserDefaults.standard
        let current = Self.pagesLocale(language: language, region: region)
        let saved = defaults.string(forKey: Self.savedPagesLocaleKey)
        if !defaults.bool(forKey: Self.savedPagesPrefsSetKey)
            || defaults.string(forKey: Self.savedPagesLangKey) != language
            || defaults.string(forKey: Self.savedPagesRegionKey) != region {
            defaults.set(language, forKey: Self.savedPagesLangKey)
            defaults.set(region, forKey: Self.savedPagesRegionKey)
            defaults.set(true, forKey: Self.savedPagesPrefsSetKey)
        }
        guard saved != current else { return false }
        if saved != nil { api.forgetSavedContentPages() }
        // After the removals are queued, UserDefaults saves lazily, so a kill between them leaves the old key
        defaults.set(current, forKey: Self.savedPagesLocaleKey)
        return saved != nil
    }

    /// The language YouTube is asked in, the device's without one chosen, and the region chosen
    private nonisolated static func pagesLocale(language: String?, region: String?) -> String {
        let lang = language ?? Bundle.main.preferredLocalizations.first ?? "en"
        return "\(lang)|\(region ?? "")"
    }

    /// Whole only, a first batch would later stand in as a shorter page
    func saveIfWhole(_ page: Page, for route: Route) {
        guard page.more == nil else { return }
        indexPlaylists(page, for: route)
        if route != .home {
            // When its first batch was fetched, as a page completed by scrolling is no newer
            api.pages.save(page, for: route, fetchedAt: pageCache[route]?.fetchedAt ?? .now)
        } else if isSignedIn {
            api.saveHome(page)
        }
    }

    /// Only called for the account signed in now, so Library and Home are saved for it alone.
    private func cache(_ page: Page, for route: Route) {
        // Rewrite expired disk copies even when unchanged so their saved timestamp refreshes
        let unchanged = pageCache[route].map {
            $0.isFresh(for: route) && ($0.page == page || $0.page.kept == page.kept)
        } ?? false
        admit(page, for: route, fetchedAt: .now)
        guard !unchanged else { return }
        if route == .library { api.saveLibrary(page) }
        saveIfWhole(page, for: route)
    }

    private func admit(_ page: Page, for route: Route, fetchedAt: Date) {
        // Expired pages are kept to show while they reload, but not those left half-loaded, which load afresh
        var expired: [Route] = []
        for (key, entry) in pageCache where entry.page.more != nil && !entry.isFresh(for: key) {
            expired.append(key)
        }
        for key in expired { pageCache[key] = nil }
        pageCache[route] = nil
        // True access-LRU, never evicting a route currently being refreshed
        while pageCache.count >= Self.pageCacheSize {
            var oldestKey: Route?
            var oldestAt: ContinuousClock.Instant?
            for (key, entry) in pageCache where pageRefreshes[key] == nil {
                if let current = oldestAt {
                    if entry.accessedAt < current { (oldestKey, oldestAt) = (key, entry.accessedAt) }
                } else {
                    (oldestKey, oldestAt) = (key, entry.accessedAt)
                }
            }
            guard let oldestKey else { break }
            pageCache[oldestKey] = nil
        }
        let version = nextPageVersion()
        pageCache[route] = CachedPage(page: page, fetchedAt: fetchedAt, version: version, firstVersion: version, accessedAt: .now)
    }

    /// Artist artwork already in memory, preferring square feed avatars over wide page banners
    func cachedArtistThumbnails(for ids: [String]) -> [String: String] {
        guard !ids.isEmpty else { return [:] }
        var found: [String: String] = [:]
        var remaining = Set(ids)
        let sources: [Route] = [.libraryArtists, .library, .home, .explore, .charts]
        for route in sources {
            guard let page = pageCache[route]?.page else { continue }
            for section in page.sections {
                guard case .cards(let shelf) = section else { continue }
                for card in shelf.cards where card.kind == .artist && remaining.contains(card.id) {
                    if let thumbnail = card.thumbnail, !thumbnail.isEmpty {
                        found[card.id] = thumbnail
                        remaining.remove(card.id)
                        if remaining.isEmpty { return found }
                    }
                }
            }
        }
        for id in remaining {
            if let thumbnail = pageCache[.artist(id)]?.page.header?.thumbnail, !thumbnail.isEmpty {
                found[id] = thumbnail
            }
        }
        return found
    }

    /// Prefetches the first screen's art off the main actor, cards then tracks, gated by network and power state
    private func prefetchHomeArt(_ page: Page) {
        homeArtPrefetch?.cancel()
        homeArtPrefetch = nil
        guard !skipsPrefetch else { return }
        homeArtPrefetch = Task.detached(priority: .userInitiated) {
            await ArtworkPrefetch.prefetch(page.sections, options: .init(carousels: 1, includeTracks: true))
        }
    }
}
