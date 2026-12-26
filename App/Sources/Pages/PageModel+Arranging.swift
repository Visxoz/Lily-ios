import Foundation
import YTMCore

extension PageModel {
    nonisolated enum ArrangeKey: Hashable, Sendable {
        case releases(YourReleases?)
        case podcast(Bool)
        case list(ListSort)
        case library([LibraryList: LibrarySort], Set<LibraryList>)
    }

    /// Pre-sort filter inputs, keyed with `sourceVersion` so `arranged` skips deep `Page` equality
    nonisolated struct FilterKey: Equatable, Sendable {
        let hidesExplicit: Bool
        let hidesPodcasts: Bool
        let filed: Set<String>
        let started: [Track]
        let listened: [String]
    }

    /// A page with its lists in order and what that came from, kept beside the cached page for its next visit
    nonisolated struct Arranged: Sendable {
        var version: UInt64
        let source: Page
        let filter: FilterKey
        let by: ArrangeKey
        var page: Page
    }

    /// Snapshot of every input `onScreen` reads for this route
    nonisolated struct ScreenKey: Equatable, Sendable {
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
    }

    nonisolated struct Transformed: Sendable {
        let page: Page
        let ownOrder: Page?
        let pinned: Section?
        let arrangedPage: Page?
    }

    nonisolated static func sortKey(for key: ScreenKey, route: Route) -> ArrangeKey? {
        if route.listsNewReleases { return .releases(key.yourReleases) }
        if route.isPodcast { return .podcast(key.oldestFirst) }
        if let sort = key.listSort { return .list(sort) }
        if route.sortsLibrary { return .library(key.librarySorts, key.libraryReversed) }
        return nil
    }

    nonisolated static func wantsOffMain(_ page: Page, route: Route, key: ScreenKey) -> Bool {
        guard sortKey(for: key, route: route) != nil else { return false }
        var count = 0
        for section in page.sections {
            count += section.itemCount
            if count > offMainThreshold { return true }
        }
        return false
    }

    nonisolated static func transform(_ fetched: Page, route: Route, key: ScreenKey, cached: Page?) -> Transformed {
        // The account's own playlists keep theirs, as the user added them and edits need every row
        var page = key.filter.hidesExplicit && fetched.header?.editable != true ? fetched.leavingOutExplicit() : fetched
        if key.filter.hidesPodcasts { page = page.leavingOutPodcasts(on: route) }
        let pinned = route == .library ? page.pinnedSection(key.pinned) : nil
        if route == .home && key.isSignedIn {
            return Transformed(
                page: page.withRecentPlays(key.heard, hiding: key.hiddenFromSpeedDial),
                ownOrder: nil, pinned: pinned, arrangedPage: nil
            )
        }
        if route.listsNewReleases {
            let shown = cached ?? page.releases(keepingTo: key.yourReleases)
            return Transformed(page: shown, ownOrder: nil, pinned: pinned, arrangedPage: shown)
        }
        if route.isPodcast {
            // Sorted before listened go, so the cap counts every row loaded
            let sorted = cached ?? page.episodes(oldestFirst: key.oldestFirst)
            let shown = key.hidesListened ? sorted.leavingOut(listened: Set(key.podcastListened)) : sorted
            return Transformed(page: shown, ownOrder: nil, pinned: pinned, arrangedPage: sorted)
        }
        if route.listsPlaylists { page = page.leavingOut(filed: key.filter.filed) }
        if route == .libraryPodcasts {
            page = page.withEpisodes(started: key.filter.started, listened: Set(key.filter.listened))
        }
        if let sort = key.listSort {
            let shown = cached ?? page.sorted(sort)
            return Transformed(page: shown, ownOrder: page, pinned: pinned, arrangedPage: shown)
        }
        guard route.sortsLibrary else {
            return Transformed(page: page, ownOrder: nil, pinned: pinned, arrangedPage: nil)
        }
        let shown = cached ?? page.sorted(key.librarySorts, reversed: key.libraryReversed, on: route)
        return Transformed(page: shown, ownOrder: nil, pinned: pinned, arrangedPage: shown)
    }
}
