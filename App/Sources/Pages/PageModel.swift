import Foundation
import Observation
import os
import YTMCore
import YTMPlayback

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
    /// Bumped each time `source` changes, so `arranged` and `rearrange` check in constant time
    @ObservationIgnored private var sourceVersion: UInt64 = 0
    /// The page generation the page shown was loaded in, a new account or music language making it old.
    @ObservationIgnored private var shownFor: Int?
    /// The page as YouTube sent it, before recent plays join Home's Speed dial, pins lead Library and its lists are
    /// sorted, so further steps, the cache, the saved feed and change checks use YouTube's
    @ObservationIgnored private var source: Page?
    /// The last lists sorted or kept to the artists chosen, so a return doesn't sort thousands of songs again
    @ObservationIgnored private var arranged: Arranged?
    /// Inputs of the last `onScreen` pass, so a repeat `rearrange` skips work in constant time
    @ObservationIgnored private var lastScreenKey: ScreenKey?
    /// In-flight off-main sort for large pages, cancelled by newer changes
    @ObservationIgnored private var rearrangeTask: Task<Void, Never>?
    /// What that sort is for, so asking again for the same one doesn't restart it
    @ObservationIgnored private var rearrangingKey: ScreenKey?

    /// Whether the page stands in for Home's feed until the next visit: the saved feed or the charts, or a feed cut
    /// short by a step that failed.
    @ObservationIgnored private var showsSaved = false
    /// Cache version of the page shown, so a newer copy cached or edited since shows on the next visit
    @ObservationIgnored private var shownVersion: UInt64?
    @ObservationIgnored private var firstVersion: UInt64?
    /// Wall-clock time when the shown page was fetched, so Home ages out after its TTL
    @ObservationIgnored private var shownAt: Date?
    @ObservationIgnored private var loadingMore = false
    /// Rows are being searched, so every batch loads for the search to cover them all
    @ObservationIgnored var searching = false
    /// The entry of the account's own playlist being dragged, which the rows it passes over mark the side of.
    @ObservationIgnored var dragged: String?
    /// Index of the dragged entry, so row hover lines resolve without scanning the playlist
    @ObservationIgnored var draggedIndex: Int?
    /// A sorted playlist or album as shown but in its own order, which a download keeps
    @ObservationIgnored private(set) var ownOrder: Page?
    /// What Delete from uploads asks about, on the page so a row's menu can ask
    var deletingUpload: UploadDeletion?

    /// Threshold above which local sorts hop off the main actor
    nonisolated static let offMainThreshold = 150

    fileprivate nonisolated enum ArrangeKey: Hashable, Sendable {
        case releases(YourReleases?)
        case podcast(Bool)
        case list(ListSort)
        case library([LibraryList: LibrarySort], Set<LibraryList>)
    }

    /// Pre-sort filter inputs, keyed with `sourceVersion` so `arranged` skips deep `Page` equality
    fileprivate nonisolated struct FilterKey: Equatable, Sendable {
        let hidesExplicit: Bool
        let hidesPodcasts: Bool
        let filed: Set<String>
        let started: [Track]
        let listened: [String]
    }

    /// A page with its lists in order and what that came from, kept beside the cached page for its next visit
    nonisolated struct Arranged: Sendable {
        fileprivate var version: UInt64
        fileprivate let source: Page
        fileprivate let filter: FilterKey
        fileprivate let by: ArrangeKey
        fileprivate var page: Page
    }

    /// Snapshot of every input `onScreen` reads for this route
    private nonisolated struct ScreenKey: Equatable, Sendable {
        let sourceVersion: UInt64
        let isSignedIn: Bool
        let filter: FilterKey
        let pinned: [Card]
        let heard: [Track]
        let hiddenFromSpeedDial: Set<String>
        let yourReleases: YourReleases?
        let oldestFirst: Bool
        let hidesListened: Bool
        /// Applied after `episodes(oldestFirst:)`, kept outside `filter` so marking one listened reuses the sort
        let podcastListened: [String]
        let listSort: ListSort?
        let librarySorts: [LibraryList: LibrarySort]
        let libraryReversed: Set<LibraryList>
        let listsPlaylists: Bool
        let listsNewReleases: Bool
        let sortsLibrary: Bool
        let isPodcast: Bool
    }

    private nonisolated struct Transformed: Sendable {
        let page: Page
        let ownOrder: Page?
        let pinned: Section?
        let arrangedKey: ArrangeKey?
        let arrangedPage: Page?
    }

    /// Shows a page the cache still holds at once, so a page returned to has no skeleton or fade.
    init(route: Route, app: AppModel) {
        self.route = route
        if app.pageGeneration > 0 {
            if let kept = app.keptPage(route) {
                show(kept.page, for: app)
            } else if route == .history, let cached = app.cachedHistory() {
                show(cached, for: app)
            }
        }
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
        // Moods and search results usually carry on with carousels
        guard route == .home else { return [.carousel] }
        var arrived = Set<String>()
        if let sections = source?.sections {
            for section in sections { arrived.insert(section.title) }
        }
        if let sections = page?.sections {
            for section in sections { arrived.insert(section.title) }
        }
        return YTMusic.homeShelves.filter { !arrived.contains($0.title) }.map(\.layout)
    }

    /// Skips the load if it already holds this generation's page, except History each visit, Home while a stand-in shows,
    /// any page once `isStale`, and one the cache holds a newer copy of.
    func appear(in app: AppModel, returning: Bool) async {
        guard app.pageGeneration > 0 else { return }
        if shownFor == app.pageGeneration {
            rearrange(in: app)
            let newer = app.keptPage(route).map { $0.version != shownVersion } ?? false
            let historyFresh = route == .history && app.cachedHistory() != nil
            if route != .history || historyFresh, !showsSaved, !newer, !isStale(in: app, returning: returning) {
                drainIfNeeded(in: app)
                return
            }
        } else {
            clear()
        }
        await load(in: app, cached: true)
    }

    /// True when remaining batches should drain automatically rather than waiting for the user to scroll
    func loadsWhole(in app: AppModel) -> Bool {
        guard let source, source.more != nil else { return false }
        return !route.pagesOnScroll || searching || app.needsFullPage(for: route, page: source)
    }

    /// Search keeps its place under the suggestions. Wait until it's visible to fetch more or warm a song.
    func visibleStep(in app: AppModel) -> Int? {
        route.isSearch && app.isSearching ? nil : step
    }

    struct Remainder {
        let page: Page
        let hidesListened: Bool
        let read: PlayerController.PlaylistStep
    }

    /// The tap plays the visible rows, the next batch always starts from YouTube's unfiltered copy
    func rest(in app: AppModel) -> Remainder? {
        guard shownFor == app.pageGeneration, let source, case .tracks? = source.more,
              !app.sortsLocally(route, page: source) else { return nil }
        let hidden = if case .podcast = route { app.hidesListened } else { false }
        return Remainder(page: source, hidesListened: hidden, read: app.playlistStep(for: route, firstVersion: firstVersion))
    }

    /// Kicks the page's step task when a sort change asks for batches not yet loaded
    func drainIfNeeded(in app: AppModel) {
        guard loadsWhole(in: app), !loadingMore else { return }
        step += 1
    }

    /// Shows a newer copy the cache holds, as one a playlist was put in, without loading: an expired copy's
    /// refresh now would bring back YouTube's list from before the edit.
    func adoptCached(in app: AppModel) {
        guard shownFor == app.pageGeneration, let kept = app.keptPage(route), kept.version != shownVersion else { return }
        // A step of the page from before the edit, landing after, would show YouTube's list over it.
        generation += 1
        loadingMore = false
        show(kept.page, for: app)
    }

    /// The old page stays while loading, its saved copy if that fails
    func refresh(in app: AppModel) async {
        // Pulling while an expired Home is updating can use the same reply.
        if route == .home, let refresh = app.pageRefreshes[route] {
            let generation = generation
            let pageGeneration = app.pageGeneration
            let updated = await refresh.value
            guard isCurrent(generation, pageGeneration, in: app), !Task.isCancelled else { return }
            if updated != nil, app.pageCache[route]?.isFresh(for: route) == true {
                adoptCached(in: app)
                return
            }
        }
        app.pageCache[route] = nil
        if route == .history { app.historyCache = nil }
        await load(in: app, cached: false)
    }

    func retry(in app: AppModel) async {
        clear()
        await load(in: app, cached: false)
    }

    func loadMore(in app: AppModel, ahead: Bool = false) async {
        guard shownFor == app.pageGeneration, let source, source.more != nil, !loadingMore else { return }
        let generation = generation
        let pageGeneration = app.pageGeneration
        loadingMore = true
        defer { if generation == self.generation { loadingMore = false } }
        guard let step = try? await app.fetchMore(of: source, for: route, firstVersion: firstVersion) else {
            // The placeholder may have come into view while the earlier request was busy.
            // Give it one go of its own, then wait until it comes back on screen.
            if ahead || Task.isCancelled, isCurrent(generation, pageGeneration, in: app) { self.step += 1 }
            return
        }
        guard isCurrent(generation, pageGeneration, in: app) else { return }
        // Keeps saves made meanwhile
        await showAsync(
            step.page.keepingLibraryState(of: self.source), for: app, generation: generation,
            pageGeneration: pageGeneration, saved: !step.whole
        )
    }

    /// Shows an edit where the reader is, `cachedVersion` and `cachedAt` matching the cache's copy, edited alike, so it is
    /// no newer to adopt on a return. `removes` says `change` only takes songs out, leaving a sorted list in order.
    func edit<R>(
        in app: AppModel, cachedVersion: UInt64? = nil, cachedAt: Date? = nil, removes: Bool = false,
        _ change: (inout Page) -> R?
    ) -> R? {
        guard var page = source, let result = change(&page) else { return nil }
        cancelRearrange()
        // No need to sort a long list again when its order stands
        if var kept = arranged, kept.version == sourceVersion,
           page.sections == source?.sections || removes && change(&kept.page) != nil {
            kept.version &+= 1
            kept.page.header = page.header
            arranged = kept
        }
        source = page
        sourceVersion &+= 1
        phase = .loaded(onScreen(page, in: app))
        if let cachedVersion {
            shownVersion = cachedVersion
            firstVersion = app.pageCache[route]?.firstVersion
        }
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
        func present(_ page: Page, saved: Bool = false) async {
            if cached, let shown = source, route.isHome || route == .history {
                // History's without row tokens, which its saved copy lacks and YouTube may renew
                let (old, new) = route == .history ? (shown.kept, page.kept) : (shown, page)
                if old.sections != new.sections || old.header != new.header { replacements += 1 }
            }
            await showAsync(page, for: app, generation: generation, pageGeneration: pageGeneration, saved: saved)
        }
        if cached, source == nil {
            // Last visit's History shows at once, YouTube's own takes its place below
            var lastVisit: Page?
            if route == .history {
                lastVisit = await app.api.pages.loadTimed(route)?.page
            } else if app.keptPage(route) == nil {
                // A saved page stands in when memory has none, serving directly if still within its TTL
                await app.seedSaved(route)
            }
            guard isCurrent(generation, pageGeneration, in: app) else { return }
            if let lastVisit { await present(lastVisit) }
        }
        if cached, let kept = app.keptPage(route) {
            if kept.version != shownVersion { await present(kept.page) }
            guard isCurrent(generation, pageGeneration, in: app) else { return }
            // A kind's whole search list would take every step again, for results that barely age.
            guard !kept.isFresh(for: route), !route.isSearchKind, let fresh = await app.refreshPage(route, since: kept.version) else { return }
            // Home's shelves differ on every load and Home never moves what is shown, so its fresh feed waits.
            let onScreen = isCurrent(generation, pageGeneration, in: app)
            let current = onScreen && (!route.isHome || !app.isSignedIn)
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
                await showAsync(fresh, for: app, generation: generation, pageGeneration: pageGeneration)
            } else if let entry = app.pageCache[route] {
                shownVersion = entry.version
                firstVersion = entry.firstVersion
                shownAt = entry.fetchedAt
            }
            return
        }
        do {
            var page = try await app.fetchPage(route, reload: !cached)
            guard isCurrent(generation, pageGeneration, in: app) else { return }
            // Edited meanwhile, the page shown is newer and resumes the step this load dropped
            guard edits == app.pageEdits[route] || self.page == nil else {
                // An edit sent just before the fetch counts too, and the cache then holds the fetched page
                adoptCached(in: app)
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
            await present(page)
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
                await present(standIn, saved: true)
            } else if case .homeMood = route, self.page == nil {
                // Back to Home's own feed, as its error page has no pills to leave by
                app.homeMood = nil
                app.showToast("\(sentence(for: error))")
            } else if route == .history, (error as? YTMError)?.kind == .notFound {
                // An emptied history, so the rows shown go too
                clear()
                phase = .failed(sentence(for: error))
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

    /// Home ages out after its TTL, other pages once the cache's copy isn't fresh unless `returning`.
    /// A search kind keeps the reader's place, bar a single-batch library search whose cached copy a library edit forgot.
    private func isStale(in app: AppModel, returning: Bool) -> Bool {
        if route == .history { return app.cachedHistory() == nil }
        if route.isSearchKind { return route.isLibrarySearch && app.keptPage(route) == nil }
        guard route.isHome else { return !returning && app.keptPage(route)?.isFresh(for: route) != true }
        guard let shownAt else { return false }
        let age = Date.now.timeIntervalSince(shownAt)
        return age < 0 || age >= AppModel.freshFor(.home)
    }

    private func clear() {
        cancelRearrange()
        phase = .loading
        source = nil
        sourceVersion &+= 1
        arranged = nil
        lastScreenKey = nil
        pinned = nil
        shownVersion = nil
        firstVersion = nil
        shownAt = nil
        showsSaved = false
    }

    /// Mixes recent plays into Speed dial and pins into Library, orders its lists and keeps new releases to the artists
    /// chosen, not a new page, so the place stays
    func rearrange(in app: AppModel) {
        guard let source, let shown = page else { return }
        let key = screenKey(for: sourceVersion, in: app)
        guard key != rearrangingKey else { return }
        cancelRearrange()
        guard key != lastScreenKey else { return }
        if Self.wantsOffMain(source, key: key), cachedArranged(for: key) == nil {
            let route = route
            let version = sourceVersion
            rearrangingKey = key
            rearrangeTask = Task { [weak self] in
                let result = await offMain { Self.transform(source, route: route, key: key, cached: nil) }
                // A cancelled one leaves the key alone, as it may be a newer sort's
                guard let self, !Task.isCancelled else { return }
                rearrangeTask = nil
                rearrangingKey = nil
                guard sourceVersion == version else { return }
                apply(result, key: key, replacing: page, in: app)
            }
            return
        }
        let result = Self.transform(source, route: route, key: key, cached: cachedArranged(for: key))
        apply(result, key: key, replacing: shown, in: app)
    }

    private func cancelRearrange() {
        rearrangeTask?.cancel()
        rearrangeTask = nil
        rearrangingKey = nil
    }

    /// Signed in, Home's Speed dial takes in this phone's recent plays heard long enough, as YouTube's seldom has them.
    /// Library's pins go to `pinned`, its filed playlists to their folders, and its lists go in the orders chosen
    private func onScreen(_ fetched: Page, in app: AppModel) -> Page {
        let key = screenKey(for: sourceVersion, in: app)
        let result = Self.transform(fetched, route: route, key: key, cached: cachedArranged(for: key))
        applyMetadata(result, key: key, in: app)
        return result.page
    }

    private func screenKey(for version: UInt64, in app: AppModel) -> ScreenKey {
        let isPodcast: Bool
        let oldestFirst: Bool
        if case .podcast(let show) = route {
            isPodcast = true
            oldestFirst = app.oldestFirstShows.contains(show)
        } else {
            isPodcast = false
            oldestFirst = false
        }
        let hidesPodcasts = route.losesPodcasts && app.hidesPodcasts
        let hidesExplicit = app.hidesExplicit
        let hidesListened = isPodcast && app.hidesListened
        let libraryListened = route == .libraryPodcasts ? app.player.listenedEpisodes : []
        let podcastListened = hidesListened ? app.player.listenedEpisodes : []
        let started = route == .libraryPodcasts ? app.startedEpisodes : []
        let filed = route.listsPlaylists ? app.filed : []
        let pinned: [Card] = if route == .library {
            hidesPodcasts ? app.pinned.filter { !$0.isPodcast } : app.pinned
        } else {
            []
        }
        let heard: [Track] = if route == .home && app.isSignedIn {
            app.history.history.heard.filter { !(hidesPodcasts && $0.isEpisode) && !(hidesExplicit && $0.isExplicit) }
        } else {
            []
        }
        return ScreenKey(
            sourceVersion: version,
            isSignedIn: app.isSignedIn,
            filter: FilterKey(
                hidesExplicit: hidesExplicit,
                hidesPodcasts: hidesPodcasts,
                filed: filed,
                started: started,
                listened: libraryListened
            ),
            pinned: pinned,
            heard: heard,
            hiddenFromSpeedDial: route == .home && app.isSignedIn ? app.hiddenFromSpeedDial : [],
            yourReleases: route.listsNewReleases ? app.yourReleases : nil,
            oldestFirst: oldestFirst,
            hidesListened: hidesListened,
            podcastListened: podcastListened,
            listSort: app.listSort(on: route),
            librarySorts: route.sortsLibrary ? app.librarySorts : [:],
            libraryReversed: route.sortsLibrary ? app.libraryReversed : [],
            listsPlaylists: route.listsPlaylists,
            listsNewReleases: route.listsNewReleases,
            sortsLibrary: route.sortsLibrary,
            isPodcast: isPodcast
        )
    }

    private func cachedArranged(for key: ScreenKey) -> Page? {
        guard let arranged, arranged.version == key.sourceVersion, arranged.filter == key.filter,
              let sortKey = Self.sortKey(for: key), arranged.by == sortKey
        else { return nil }
        return arranged.page
    }

    private nonisolated static func sortKey(for key: ScreenKey) -> ArrangeKey? {
        if key.listsNewReleases { return .releases(key.yourReleases) }
        if key.isPodcast { return .podcast(key.oldestFirst) }
        if let sort = key.listSort { return .list(sort) }
        if key.sortsLibrary { return .library(key.librarySorts, key.libraryReversed) }
        return nil
    }

    private nonisolated static func wantsOffMain(_ page: Page, key: ScreenKey) -> Bool {
        guard sortKey(for: key) != nil else { return false }
        var count = 0
        for section in page.sections {
            count += section.itemCount
            if count > offMainThreshold { return true }
        }
        return false
    }

    private nonisolated static func transform(_ fetched: Page, route: Route, key: ScreenKey, cached: Page?) -> Transformed {
        // The account's own playlists keep theirs, as the user added them and edits need every row
        var page = key.filter.hidesExplicit && fetched.header?.editable != true ? fetched.leavingOutExplicit() : fetched
        if key.filter.hidesPodcasts { page = page.leavingOutPodcasts(on: route) }
        let pinned = route == .library ? page.pinnedSection(key.pinned) : nil
        if route == .home && key.isSignedIn {
            return Transformed(
                page: page.withRecentPlays(key.heard, hiding: key.hiddenFromSpeedDial),
                ownOrder: nil, pinned: pinned, arrangedKey: nil, arrangedPage: nil
            )
        }
        if key.listsNewReleases {
            let shown = cached ?? page.releases(keepingTo: key.yourReleases)
            return Transformed(
                page: shown, ownOrder: nil, pinned: pinned,
                arrangedKey: .releases(key.yourReleases), arrangedPage: shown
            )
        }
        if key.isPodcast {
            // Sorted before listened go, so the cap counts every row loaded
            let sorted = cached ?? page.episodes(oldestFirst: key.oldestFirst)
            let shown = key.hidesListened ? sorted.leavingOut(listened: Set(key.podcastListened)) : sorted
            return Transformed(
                page: shown, ownOrder: nil, pinned: pinned,
                arrangedKey: .podcast(key.oldestFirst), arrangedPage: sorted
            )
        }
        if key.listsPlaylists { page = page.leavingOut(filed: key.filter.filed) }
        if route == .libraryPodcasts {
            page = page.withEpisodes(started: key.filter.started, listened: Set(key.filter.listened))
        }
        let ownOrder = key.listSort == nil ? nil : page
        if let sort = key.listSort {
            let shown = cached ?? page.sorted(sort)
            return Transformed(
                page: shown, ownOrder: ownOrder, pinned: pinned,
                arrangedKey: .list(sort), arrangedPage: shown
            )
        }
        guard key.sortsLibrary else {
            return Transformed(page: page, ownOrder: ownOrder, pinned: pinned, arrangedKey: nil, arrangedPage: nil)
        }
        let shown = cached ?? page.sorted(key.librarySorts, reversed: key.libraryReversed, on: route)
        return Transformed(
            page: shown, ownOrder: ownOrder, pinned: pinned,
            arrangedKey: .library(key.librarySorts, key.libraryReversed), arrangedPage: shown
        )
    }

    private func applyMetadata(_ result: Transformed, key: ScreenKey, in app: AppModel) {
        if route == .library, result.pinned != pinned { pinned = result.pinned }
        ownOrder = result.ownOrder
        if let source, let arrangedKey = result.arrangedKey, let arrangedPage = result.arrangedPage {
            let kept = Arranged(version: key.sourceVersion, source: source, filter: key.filter, by: arrangedKey, page: arrangedPage)
            arranged = kept
            app.pageCache[route]?.arranged = kept
        }
        lastScreenKey = key
    }

    private func apply(_ result: Transformed, key: ScreenKey, replacing shown: Page?, in app: AppModel) {
        applyMetadata(result, key: key, in: app)
        if result.page != shown { phase = .loaded(result.page) }
    }

    private func show(_ page: Page, for app: AppModel, saved: Bool = false) {
        cancelRearrange()
        source = page
        sourceVersion &+= 1
        // Still in order from its last visit
        if var kept = app.pageCache[route]?.arranged, kept.source == page {
            kept.version = sourceVersion
            arranged = kept
        }
        phase = .loaded(onScreen(page, in: app))
        finishShow(for: app, entry: app.pageCache[route], saved: saved)
    }

    /// Offloads large local sorts off the main actor while keeping small pages synchronous
    private func showAsync(
        _ page: Page, for app: AppModel, generation: Int, pageGeneration: Int, saved: Bool = false
    ) async {
        cancelRearrange()
        let startingVersion = sourceVersion
        // A newer batch may arrive while a long list sorts
        let entry = app.pageCache[route]
        let nextVersion = startingVersion &+ 1
        let key = screenKey(for: nextVersion, in: app)
        let result: Transformed
        if Self.wantsOffMain(page, key: key) {
            let route = route
            result = await offMain { Self.transform(page, route: route, key: key, cached: nil) }
            guard isCurrent(generation, pageGeneration, in: app) else { return }
            // an edit landed mid-sort, so drop this copy but bump step so loading carries on from the edited page
            guard sourceVersion == startingVersion else {
                step += 1
                return
            }
        } else {
            result = Self.transform(page, route: route, key: key, cached: nil)
        }
        source = page
        sourceVersion = nextVersion
        applyMetadata(result, key: key, in: app)
        phase = .loaded(result.page)
        finishShow(for: app, entry: entry, saved: saved)
        // Re-apply if a sort or filter changed while sorting off the main actor
        if screenKey(for: sourceVersion, in: app) != key { rearrange(in: app) }
    }

    private func finishShow(for app: AppModel, entry: CachedPage?, saved: Bool) {
        shownFor = app.pageGeneration
        if let entry {
            shownVersion = entry.version
            firstVersion = entry.firstVersion
            shownAt = entry.fetchedAt
        } else {
            shownVersion = nil
            firstVersion = nil
            shownAt = .now
        }
        showsSaved = saved
        step += 1
    }
}

extension Route {
    var listsPlaylists: Bool { self == .library || self == .libraryPlaylists }
    /// The Library list whose order this page follows, uploaded albums going with Albums
    var librarySortList: LibraryList? { LibraryList(self) ?? (self == .libraryUploadedAlbums ? .albums : nil) }
    var sortsLibrary: Bool { self == .library || librarySortList != nil }
    /// Pages whose order is kept by ID, fixed names for local ones so they never clash with YouTube's
    var listID: String? {
        switch self {
        case .playlist(let id), .album(let id): id
        case .libraryUploads: "uploads"
        case .libraryUploadedArtists: "uploadedArtists"
        case .downloads: "downloads"
        case .yourFiles: "yourFiles"
        case .localPlaylist(let id): "local:\(id.uuidString)"
        case .folder(let id): "folder:\(id.uuidString)"
        default: nil
        }
    }
    var listsUploadedSongs: Bool { self == .libraryUploads || isUpload }
    static let uploadLists: [Route] = [.libraryUploads, .libraryUploadedAlbums, .libraryUploadedArtists]
    var listsUploads: Bool { Self.uploadLists.contains(self) }
    /// Library's pages and playlists, whose loaded rows a search field narrows
    var searchesRows: Bool {
        switch self {
        case .library, .libraryPlaylists, .libraryAlbums, .libraryArtists, .librarySongs, .libraryUploads, .libraryUploadedAlbums,
             .libraryUploadedArtists, .libraryPodcasts, .history, .downloads, .yourFiles, .folder, .localPlaylist, .playlist: true
        default: false
        }
    }
    /// Library and its See all pages of cards.
    var showsPinBadges: Bool {
        switch self {
        case .library, .libraryPlaylists, .libraryAlbums, .libraryArtists, .libraryPodcasts, .libraryUploadedAlbums, .libraryUploadedArtists, .folder: true
        default: false
        }
    }
    /// Long track lists and search results load more as the reader nears the end
    var pagesOnScroll: Bool {
        switch self {
        case .search, .playlist, .librarySongs, .podcast: true
        default: false
        }
    }
    var isSearchKind: Bool {
        if case .search(_, _?) = self { true } else { false }
    }
    var isLibrarySearch: Bool {
        if case .search(_, let kind?) = self { kind.scoped } else { false }
    }
    var isSearch: Bool {
        if case .search = self { true } else { false }
    }
    /// What Hide podcasts clears, History keeping plays made
    var losesPodcasts: Bool { listsPlaylists || isHome || isSearch }
}
