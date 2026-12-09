import Observation
import os
import YTMCore

/// Each load is numbered, so a late result of one the screen has moved past never shows.
@Observable
final class PageModel {
    private static let log = Logger(subsystem: "Lily", category: "pages")

    enum Phase {
        case loading
        case loaded(Page)
        case failed(String)
    }

    let route: Route
    private(set) var phase = Phase.loading
    /// Library's Pinned row, drawn above its sections so they keep their places as it comes and goes.
    private(set) var pinned: Section?
    /// Counts the pages shown, so the screen asks for the next step of `Page.more` once the last has arrived.
    private(set) var step = 0
    /// Counts pages that replaced what was shown on a return, which start from the top: the place was the old page's.
    private(set) var replacements = 0

    @ObservationIgnored private var generation = 0
    /// The page generation the page shown was loaded in, a new account or music language making it old.
    @ObservationIgnored private var shownFor: Int?
    /// The page as YouTube sent it, before recent plays join Home's Speed dial, pins lead Library and its lists are
    /// sorted, so further steps, the cache, the saved feed and change checks use YouTube's
    @ObservationIgnored private var source: Page?
    /// The last lists sorted or kept to the artists chosen, so a return doesn't sort thousands of songs again
    @ObservationIgnored private var arranged: (from: Page, by: AnyHashable, page: Page)?

    /// Whether the page stands in for Home's feed until the next visit: the saved feed or the charts, or a feed cut
    /// short by a step that failed.
    @ObservationIgnored private var showsSaved = false
    /// When the cache took the page shown (or it was shown, uncached), so Home loads afresh once no longer fresh, and
    /// a newer copy cached since shows on the next visit.
    @ObservationIgnored private var shownAt: ContinuousClock.Instant?
    @ObservationIgnored private var loadingMore = false
    /// The entry of the account's own playlist being dragged, which the rows it passes over mark the side of.
    @ObservationIgnored var dragged: String?
    /// What Delete from uploads asks about, on the page so a row's menu can ask
    var deletingUpload: UploadDeletion?

    /// Shows a page the cache still holds at once, so a page returned to has no skeleton or fade.
    init(route: Route, app: AppModel) {
        self.route = route
        if app.pageGeneration > 0, let kept = app.keptPage(route) { show(kept.page, for: app) }
    }

    var page: Page? {
        if case .loaded(let page) = phase { page } else { nil }
    }

    /// From YouTube's copy
    var duplicates: [Track] {
        source?.duplicates ?? []
    }

    /// Asked of YouTube's copy as Hide listened shortens what shows, reading the page too so it updates with it
    var sortsOldestFirst: Bool {
        page != nil && source?.sortsOldestFirst == true
    }

    /// The layouts of Home's shelves yet to come: neither sent (YouTube's may be dropped) nor shown.
    var shelvesToCome: [CardLayout?] {
        let arrived = Set(((source?.sections ?? []) + (page?.sections ?? [])).map(\.title))
        return YTMusic.homeShelves.filter { !arrived.contains($0.title) }.map(\.layout)
    }

    /// Skips the load if it already holds this generation's page, except History each visit, Home while a stand-in shows,
    /// any page once `isStale`, and one the cache holds a newer copy of.
    func appear(in app: AppModel, returning: Bool) async {
        guard app.pageGeneration > 0 else { return }
        if shownFor == app.pageGeneration {
            rearrange(in: app)
            let newer = app.keptPage(route).map { $0.at != shownAt } ?? false
            if route != .history, !showsSaved, !newer, !isStale(in: app, returning: returning) { return }
        } else {
            clear()
        }
        await load(in: app, cached: true)
    }

    /// Shows a newer copy the cache holds, as one a playlist was put in, without loading: an expired copy's
    /// refresh now would bring back YouTube's list from before the edit.
    func adoptCached(in app: AppModel) {
        guard shownFor == app.pageGeneration, let kept = app.keptPage(route), kept.at != shownAt else { return }
        // A step of the page from before the edit, landing after, would show YouTube's list over it.
        generation += 1
        loadingMore = false
        show(kept.page, for: app)
    }

    /// The old page stays while loading, its saved copy if that fails
    func refresh(in app: AppModel) async {
        app.pageCache[route] = nil
        await load(in: app, cached: false)
    }

    func retry(in app: AppModel) async {
        clear()
        await load(in: app, cached: false)
    }

    func loadMore(in app: AppModel) async {
        guard let source, source.more != nil, !loadingMore else { return }
        let generation = generation
        let pageGeneration = app.pageGeneration
        loadingMore = true
        defer { if generation == self.generation { loadingMore = false } }
        // Nil after a failed search step, so step stays and the bones ask again only once scrolled back to
        guard let step = try? await app.fetchMore(of: source, for: route) else {
            // Scrolled off meanwhile, an ask the bones made on their return was turned away, so they ask again
            if Task.isCancelled, isCurrent(generation, pageGeneration, in: app) { self.step += 1 }
            return
        }
        guard isCurrent(generation, pageGeneration, in: app) else { return }
        // Keeps saves made meanwhile
        show(step.page.keepingLibraryState(of: self.source), for: app, saved: !step.whole)
    }

    /// Shows an edit to the page where the reader is, answering what `change` gave. `cachedAt` is when the cache took
    /// its copy, edited alike, which is then no newer to adopt on a return.
    func edit<R>(in app: AppModel, cachedAt: ContinuousClock.Instant? = nil, _ change: (inout Page) -> R?) -> R? {
        guard var page = source, let result = change(&page) else { return nil }
        source = page
        phase = .loaded(onScreen(page, in: app))
        if let cachedAt { shownAt = cachedAt }
        return result
    }

    private func load(in app: AppModel, cached: Bool) async {
        generation += 1
        let generation = generation
        let pageGeneration = app.pageGeneration
        let revision = app.libraryRevisions[route]
        let edits = app.pageEdits[route]
        // No step of the page shown starts meanwhile, as it would land over this load's page. Cleared before what this
        // load shows asks for its own next step.
        loadingMore = true
        defer { if generation == self.generation { loadingMore = false } }
        // Only Home's and History's pages start from the top, and only when changed; others keep the reader's place.
        func present(_ page: Page, saved: Bool = false) {
            if cached, let shown = source, route == .home || route == .history,
               shown.sections != page.sections || shown.header != page.header {
                replacements += 1
            }
            show(page, for: app, saved: saved)
        }
        // A saved page stands in, expired, when memory has none
        if cached, source == nil, app.keptPage(route) == nil {
            await app.seedSaved(route)
            guard isCurrent(generation, pageGeneration, in: app) else { return }
        }
        if cached, let kept = app.keptPage(route) {
            if kept.at != shownAt { present(kept.page) }
            // A kind's whole search list would take every step again, for results that barely age.
            guard !kept.isFresh, !route.pagesOnScroll, let fresh = await app.refreshPage(route, since: kept.at) else { return }
            // Home's shelves differ on every load and Home never moves what is shown, so its fresh feed waits.
            let onScreen = isCurrent(generation, pageGeneration, in: app)
            let current = onScreen && (route != .home || !app.isSignedIn)
            let swap = current && (fresh.sections != source?.sections || fresh.header != source?.header)
            // Whether the refresh cached what it brought, not merely that another load replaced the copy.
            let ours = app.pageCache[route]?.page == fresh
            if onScreen || ours {
                let outcome = swap ? "swapped in" : ours ? "cached for the next visit" : "dropped"
                Self.log.debug("refreshed an expired page: \(outcome, privacy: .public)")
            }
            guard current else { return }
            if swap {
                // Where the reader has got to stays.
                show(fresh, for: app)
            } else {
                shownAt = app.pageCache[route]?.at ?? shownAt
            }
            return
        }
        do {
            var page = try await app.fetchPage(route)
            guard isCurrent(generation, pageGeneration, in: app) else { return }
            // Edited meanwhile, the page shown is newer and resumes the step this load dropped
            guard edits == app.pageEdits[route] || self.page == nil else {
                step += 1
                return
            }
            if revision != app.libraryRevisions[route] {
                // Saved or subscribed to while it loaded, as on the page it replaces, and so in the copy cached.
                let kept = page.keepingLibraryState(of: source)
                if app.pageCache[route]?.page == page {
                    app.pageCache[route]?.page = kept
                    app.resave(route)
                }
                page = kept
            }
            present(page)
        } catch {
            // A change of account or music language cancels the last requests, whose failure is no news.
            guard isCurrent(generation, pageGeneration, in: app) else { return }
            // This load dropped any step of the page shown in flight, so the page carries on from where it was.
            guard !Task.isCancelled else {
                if self.page != nil { step += 1 }
                return
            }
            // The saved feed or the charts stand in only once every request has failed, and the next visit asks
            // again; a feed on screen stays instead.
            if route == .home, self.page == nil, let standIn = await app.homeStandIn() {
                guard isCurrent(generation, pageGeneration, in: app) else { return }
                present(standIn, saved: true)
            } else if self.page == nil {
                phase = .failed(sentence(for: error))
            } else {
                // What was shown stays and carries on from where it was.
                rearrange(in: app)
                app.showToast("\(sentence(for: error))")
                step += 1
            }
        }
    }

    private func isCurrent(_ generation: Int, _ pageGeneration: Int, in app: AppModel) -> Bool {
        generation == self.generation && pageGeneration == app.pageGeneration
    }

    /// Home ages out, as the app stays alive for days; other pages once the cache's copy isn't fresh, unless
    /// `returning`. A search kind never, as a reload loses the place.
    private func isStale(in app: AppModel, returning: Bool) -> Bool {
        if route.pagesOnScroll { return false }
        guard route == .home else { return !returning && app.keptPage(route)?.isFresh != true }
        guard let shownAt else { return false }
        return shownAt.duration(to: .now) >= AppModel.pageFreshFor
    }

    private func clear() {
        phase = .loading
        source = nil
        arranged = nil
        pinned = nil
        shownAt = nil
        showsSaved = false
    }

    /// Mixes recent plays into Speed dial and pins into Library, orders its lists and keeps new releases to the artists
    /// chosen, not a new page, so the place stays
    func rearrange(in app: AppModel) {
        guard let source, let shown = page else { return }
        let latest = onScreen(source, in: app)
        if latest != shown { phase = .loaded(latest) }
    }

    /// Signed in, Home's Speed dial takes in this phone's recent plays heard long enough, as YouTube's seldom has them.
    /// Library's pins go to `pinned`, its filed playlists to their folders, and its lists go in the orders chosen
    private func onScreen(_ fetched: Page, in app: AppModel) -> Page {
        // The account's own playlists keep theirs, as the user added them and edits need every row
        var page = app.hidesExplicit && fetched.header?.editable != true ? fetched.leavingOutExplicit() : fetched
        let hidesPodcasts = route.losesPodcasts && app.hidesPodcasts
        if hidesPodcasts { page = page.leavingOutPodcasts(on: route) }
        if route == .library {
            let pins = page.pinnedSection(hidesPodcasts ? app.pinned.filter { !$0.isPodcast } : app.pinned)
            if pins != pinned { pinned = pins }
        }
        if route == .home && app.isSignedIn {
            let hidesExplicit = app.hidesExplicit
            let heard = app.history.history.heard.filter { !(hidesPodcasts && $0.isEpisode) && !(hidesExplicit && $0.isExplicit) }
            return page.withRecentPlays(heard)
        }
        if route.listsNewReleases {
            let yours = app.yourReleases
            return arranging(page, by: yours) { $0.releases(keepingTo: yours) }
        }
        if case .podcast(let show) = route {
            let oldest = app.oldestFirstShows.contains(show)
            // Sorted before listened go, so the cap counts every row loaded
            let sorted = arranging(page, by: oldest) { $0.episodes(oldestFirst: oldest) }
            return app.hidesListened ? sorted.leavingOut(listened: Set(app.player.listenedEpisodes)) : sorted
        }
        if route.listsPlaylists { page = page.leavingOut(filed: app.filed) }
        if route == .libraryPodcasts { page = page.withEpisodes(started: app.startedEpisodes, listened: Set(app.player.listenedEpisodes)) }
        guard route.sortsLibrary else { return page }
        let sorts = app.librarySorts
        return arranging(page, by: sorts) { $0.sorted(sorts, on: route) }
    }

    private func arranging(_ page: Page, by key: some Hashable, _ arrange: (Page) -> Page) -> Page {
        if let arranged, arranged.by == AnyHashable(key), arranged.from == page { return arranged.page }
        let shown = arrange(page)
        arranged = (page, AnyHashable(key), shown)
        return shown
    }

    private func show(_ page: Page, for app: AppModel, saved: Bool = false) {
        source = page
        phase = .loaded(onScreen(page, in: app))
        shownFor = app.pageGeneration
        shownAt = app.pageCache[route]?.at ?? .now
        showsSaved = saved
        step += 1
    }
}

extension Route {
    var listsPlaylists: Bool { self == .library || self == .libraryPlaylists }
    var sortsLibrary: Bool { self == .library || self == .libraryUploadedAlbums || LibraryList(self) != nil }
    var listsUploadedSongs: Bool { self == .libraryUploads || isUpload }
    static let uploadLists: [Route] = [.libraryUploads, .libraryUploadedAlbums, .libraryUploadedArtists]
    var listsUploads: Bool { Self.uploadLists.contains(self) }
    /// Library and its See all pages of cards.
    var showsPinBadges: Bool {
        switch self {
        case .library, .libraryPlaylists, .libraryAlbums, .libraryArtists, .libraryPodcasts, .libraryUploadedAlbums, .libraryUploadedArtists, .folder: true
        default: false
        }
    }
    /// One kind's search results run to hundreds of rows, so each step waits for the reader to near the end.
    var pagesOnScroll: Bool {
        if case .search(_, _?) = self { true } else { false }
    }
    var isSearch: Bool {
        if case .search = self { true } else { false }
    }
    /// What Hide podcasts clears, History keeping plays made
    var losesPodcasts: Bool { listsPlaylists || self == .home || isSearch }
}
