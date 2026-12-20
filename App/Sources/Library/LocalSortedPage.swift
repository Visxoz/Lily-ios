import SwiftUI
import YTMCore

/// A local page with its own sort menu, big lists re-sorting off the main actor
struct LocalSortedPage: View {
    let page: Page
    let route: Route
    var sorts: [LibrarySort] = LibrarySort.listSorts
    var usesDefaultLabel = true
    var sortable = true

    @Environment(AppModel.self) private var app
    @Environment(\.offPage) private var offPage
    @State private var cache = SortCache()
    // Bumped when an off-main sort lands, as the cache itself isn't observed
    @State private var landed = 0

    private nonisolated struct SortInput: Equatable, Sendable {
        let page: Page
        let sort: ListSort
    }

    /// Kept out of observation so filling it while drawing never loops
    private final class SortCache {
        private var source: Page?
        private var sort: ListSort?
        private(set) var sorted: Page?

        func hit(_ page: Page, _ sort: ListSort) -> Page? {
            self.sort == sort && source == page ? sorted : nil
        }

        func store(_ page: Page, _ sort: ListSort, _ sorted: Page) {
            source = page
            self.sort = sort
            self.sorted = sorted
        }

        // Unsorted rows stay up as the last order, so a first pick on a big list sorts off main too
        func keepUnsorted(_ page: Page) {
            source = nil
            sort = nil
            sorted = page
        }
    }

    var body: some View {
        let _ = landed
        let count = page.sections.first?.itemCount ?? 0
        let canSort = sortable && count > 1
        let saved = canSort ? app.listSort(on: route) : nil
        let sort = saved?.clamped(to: sorts)
        let big = count > PageModel.offMainThreshold
        PageContent(page: shown(sort, big: big), route: route)
            .modifier(RowSearchField(route: route))
            .toolbar {
                if canSort, let id = route.listID {
                    ToolbarItem(placement: .topBarTrailing) {
                        ListSortMenu(id: id, sort: saved, sorts: sorts, usesDefaultLabel: usesDefaultLabel)
                    }
                }
            }
            .task(id: !offPage && big ? sort.map { SortInput(page: page, sort: $0) } : nil) {
                guard !offPage, let sort, big, cache.hit(page, sort) == nil else { return }
                let source = page
                let sorted = await offMain { source.sorted(sort) }
                guard !Task.isCancelled else { return }
                cache.store(source, sort, sorted)
                landed &+= 1
            }
    }

    /// Big lists keep their last order while the new one sorts, only a cold open sorts straight away so it never flashes
    private func shown(_ sort: ListSort?, big: Bool) -> Page {
        guard let sort else {
            cache.keepUnsorted(page)
            return page
        }
        if let hit = cache.hit(page, sort) { return hit }
        if big, let last = cache.sorted?.sections.first, last.title == page.sections[0].title {
            // Only the rows wait, so the header and later sections stay current
            var stale = page
            stale.sections[0] = last
            return stale
        }
        let sorted = page.sorted(sort)
        cache.store(page, sort, sorted)
        return sorted
    }
}
