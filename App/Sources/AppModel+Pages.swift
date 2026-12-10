import Foundation
import os
import UIKit
import YTMCore

struct CachedPage {
    var page: Page
    var at: ContinuousClock.Instant

    var isFresh: Bool { at.duration(to: .now) < AppModel.pageFreshFor }
}

extension AppModel {
    static let pageCacheSize = 12
    static let pageFreshFor: Duration = .seconds(5 * 60)
    private static let log = Logger(subsystem: "Lily", category: "pages")

    /// The cached copy of `route`, an expired one too, which shows while it reloads. One left half-loaded is none
    /// once expired, as its continuation has expired too.
    func keptPage(_ route: Route) -> CachedPage? {
        guard let kept = pageCache[route], kept.isFresh || kept.page.more == nil else { return nil }
        return kept
    }

    /// History isn't cached, so a song just played shows next time. Leaving the screen doesn't cancel the request: the
    /// page still lands in the cache. If YouTube fails, a downloaded album or playlist falls back to the phone's songs.
    func fetchPage(_ route: Route) async throws -> Page {
        // A History load under way may predate plays taken off it
        if let load = pageLoads[route], route != .history || historyRemovals.isEmpty { return try await load.value }
        let generation = pageGeneration
        let edits = pageEdits[route]
        let ahead = route == .home ? homeAhead.take() : nil
        let load = Task<Page, any Error> { [api] in
            defer { if generation == self.pageGeneration { self.pageLoads[route] = nil } }
            if route == .history { await self.sendHistoryRemovals() }
            let page: Page
            do {
                if let ahead {
                    page = try await withTaskCancellationHandler { try await ahead.value } onCancel: { ahead.cancel() }
                } else {
                    page = try await api.page(route, sorts: await self.savedSorts())
                }
            } catch {
                if !Task.isCancelled, let local = self.player.downloads.page(for: route) { return local }
                throw error
            }
            // Edited meanwhile, as Library is by a rename, the copy fetched is older than the edit: the cached one,
            // edited alike, stands instead, and with none it is left uncached.
            if edits != self.pageEdits[route] { return self.pageCache[route]?.page ?? page }
            if generation == self.pageGeneration, route != .history {
                self.cache(page, for: route)
                if route == .home { self.prefetchHomeArt(page) }
            }
            return page
        }
        pageLoads[route] = load
        return try await load.value
    }

    /// The expired page whole again, nil if any step fails, kept unless forgotten or edited meanwhile
    func refreshPage(_ route: Route, since: ContinuousClock.Instant) async -> Page? {
        if let refresh = pageRefreshes[route] { return await refresh.value }
        let generation = pageGeneration
        let edits = pageEdits[route]
        let revision = libraryRevisions[route]
        let refresh = Task<Page?, Never> { [api] in
            defer { if generation == self.pageGeneration { self.pageRefreshes[route] = nil } }
            var fresh: Page
            do {
                var page = try await api.page(route, sorts: await self.savedSorts())
                while page.more != nil {
                    let step = try await api.loadStep(page)
                    guard step.whole else { throw YTMError(.network, "Part of the page couldn't be loaded.") }
                    page = step.page
                }
                fresh = page
            } catch {
                // Cancelled, the account changed, which is no failure.
                guard !Task.isCancelled else { return nil }
                Self.log.warning("could not refresh the page: \(sentence(for: error), privacy: .public)")
                return self.player.downloads.online == false ? self.player.downloads.page(for: route) : nil
            }
            guard generation == self.pageGeneration, let entry = self.pageCache[route], edits == self.pageEdits[route]
            else { return nil }
            if revision != self.libraryRevisions[route] { fresh = fresh.keepingLibraryState(of: entry.page) }
            if entry.at == since { self.cache(fresh, for: route) }
            return fresh
        }
        pageRefreshes[route] = refresh
        return await refresh.value
    }

    /// A page cut short by a failed step is dropped from the cache, so the next visit asks again.
    /// Leaving the screen doesn't cancel it; a step of a page refreshed meanwhile never lands.
    func fetchMore(of page: Page, for route: Route) async throws -> (page: Page, whole: Bool)? {
        let generation = pageGeneration
        let since = pageCache[route]?.at
        let step = try await Task { [api] in try await api.loadStep(page) }.value
        if !step.whole {
            Self.log.warning("could not load more of the page")
            // Failed with more to ask, nothing changed, so the page waits for the next ask
            if step.page.more != nil { return nil }
        }
        if generation == pageGeneration, let kept = pageCache[route], kept.at == since {
            if step.whole {
                let whole = step.page.keepingLibraryState(of: kept.page)
                pageCache[route]?.page = whole
                saveIfWhole(whole, for: route)
            } else {
                pageCache[route] = nil
            }
        }
        return step
    }

    /// Read once the settings are, so Library's lists never load in the default order first
    private func savedSorts() async -> [LibraryList: LibrarySort] {
        await settings.load()
        return settings.value.librarySorts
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
        api.forgetSavedLibrary()
        for route in routes {
            forget(route)
            pageEdits[route, default: 0] += 1
            pageLoads[route] = nil
        }
    }

    /// The saved copy too, as a forgotten page has changed
    func forget(_ route: Route) {
        pageCache[route] = nil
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
        if let page = pageCache[route]?.page, page.more == nil {
            api.pages.save(page, for: route)
        } else {
            api.pages.remove(route)
        }
    }

    /// After the player changed the account's library by rating a song.
    func libraryChanged() {
        for route in [Route.likedSongs, .library, .libraryPlaylists] { forget(route) }
        // Marked only, the next read after a follow or saved album takes the songs again
        songsAsked += 1
    }

    /// Stands in while YouTube keeps refusing the feed, read off the main actor; nil signed out.
    func homeStandIn() async -> Page? {
        guard isSignedIn else { return nil }
        return await api.homeStandIn()
    }

    /// Last run's Library, as an expired copy, so it shows at once while a fresh one loads. Only where no Library
    /// has loaded meanwhile, and for the account it was saved for.
    func seedLibrary() async {
        let generation = pageGeneration
        guard let saved = await api.savedLibrary(), generation == pageGeneration, pageCache[.library] == nil else { return }
        pageCache[.library] = CachedPage(page: saved, at: .now - Self.pageFreshFor)
    }

    /// The saved page, shown expired while a fresh one loads, unless superseded meanwhile
    func seedSaved(_ route: Route) async {
        // Offline a download shows the phone's page instead, listing only what plays
        guard api.pages.keeps(route), player.downloads.online != false || player.downloads.page(for: route) == nil else { return }
        let generation = pageGeneration
        let edits = pageEdits[route]
        guard let saved = await api.pages.load(route), generation == pageGeneration, keptPage(route) == nil,
              edits == pageEdits[route]
        else { return }
        admit(saved, for: route, at: .now - Self.pageFreshFor)
    }

    /// Whole only, a first batch would later stand in as a shorter page
    private func saveIfWhole(_ page: Page, for route: Route) {
        guard page.more == nil else { return }
        if route != .home {
            api.pages.save(page, for: route)
        } else if isSignedIn {
            api.saveHome(page)
        }
    }

    /// Only called for the account signed in now, so Library and Home are saved for it alone.
    private func cache(_ page: Page, for route: Route) {
        // The disk copy stands if alike as saved, as seeded own playlists are stripped
        let unchanged = pageCache[route].map { $0.page == page || $0.page.kept == page.kept } ?? false
        admit(page, for: route, at: .now)
        guard !unchanged else { return }
        if route == .library { api.saveLibrary(page) }
        saveIfWhole(page, for: route)
    }

    private func admit(_ page: Page, for route: Route, at: ContinuousClock.Instant) {
        // Expired pages are kept to show while they reload, but not those left half-loaded, which load afresh.
        pageCache = pageCache.filter { $0.value.isFresh || $0.value.page.more == nil }
        pageCache[route] = nil
        // Never one being refreshed, a loop as skipping those can leave it over the cap
        while pageCache.count >= Self.pageCacheSize,
              let oldest = pageCache.filter({ pageRefreshes[$0.key] == nil }).min(by: { $0.value.at < $1.value.at })?.key {
            pageCache[oldest] = nil
        }
        pageCache[route] = CachedPage(page: page, at: at)
    }

    /// Active window's scale, or any connected window's, nil before a scene connects
    private var displayScale: CGFloat? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard let scale = scene?.screen.scale, scale > 0 else { return nil }
        return scale
    }

    /// Prefetches the first screen's art off the main actor, cards then tracks so one burst runs at a time
    private func prefetchHomeArt(_ page: Page) {
        homeArtPrefetch?.cancel()
        let cardEdge = displayScale.map { CardView.artPixels(scale: $0) }
        homeArtPrefetch = Task.detached(priority: .userInitiated) {
            var cards: [String] = []
            var tracks: [String] = []
            var sawCarousel = false
            var sawTracks = false
            for section in page.sections {
                switch section {
                case .cards(let section) where section.layout == .speedDial:
                    if cardEdge != nil { cards += section.cards.prefix(9).compactMap(\.thumbnail) }
                case .cards(let section) where section.layout == .carousel && !sawCarousel:
                    sawCarousel = true
                    if cardEdge != nil { cards += section.cards.prefix(6).compactMap(\.thumbnail) }
                case .tracks(let section) where !sawTracks:
                    sawTracks = true
                    tracks += section.tracks.prefix(10).compactMap(\.thumbnail)
                default:
                    break
                }
            }
            if let cardEdge, !cards.isEmpty, !Task.isCancelled {
                await ImagePipeline.shared.prefetch(cards, pixelEdge: cardEdge)
            }
            if !tracks.isEmpty, !Task.isCancelled {
                await ImagePipeline.shared.prefetch(tracks, pixelEdge: ImagePipeline.smallEdge)
            }
        }
    }
}
