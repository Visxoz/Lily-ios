import SwiftUI
import YTMCore

struct SearchScreen: View {
    private static let suggestDelay: Duration = .milliseconds(280)
    private static let suggestFrom = 2
    private static let suggestionLimit = 8

    /// Static filter tables for the four sign-in and podcast-hiding combinations, zero allocations per keystroke
    private struct FilterSet {
        let kinds: [SearchKind]
        let titles: [LocalizedStringResource]

        init(signedIn: Bool, hidesPodcasts: Bool) {
            kinds = SearchKind.allCases.filter { kind in
                kind.scoped ? signedIn : !(hidesPodcasts && (kind == .podcasts || kind == .episodes))
            }
            titles = ["All"] + kinds.map { "\($0.title)" }
        }
    }

    private static let filterSets = [
        FilterSet(signedIn: false, hidesPodcasts: false),
        FilterSet(signedIn: false, hidesPodcasts: true),
        FilterSet(signedIn: true, hidesPodcasts: false),
        FilterSet(signedIn: true, hidesPodcasts: true),
    ]

    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var query = ""
    /// Typed since focusing the field, so suggestions replace the recent searches.
    @State private var typed = false
    @State private var suggestions: [String] = []
    @State private var shown: String?
    /// An index into `filters`, each new search starts on All with its top result
    @State private var filter = 0
    /// Counts asks for the field, `isSearching` may be on with the keyboard gone
    @State private var focusRequests = 0

    var body: some View {
        @Bindable var app = app
        let filterSet = self.filterSet
        // Before the first search and until something is typed, the landing fills the page.
        let landing = showsRecent && (app.isSearching || shown == nil)
        // The results stay in the tree under the choices, so cancelling a search shows them again where they were.
        ZStack {
            if let shown {
                // Checked, as a switch flipped in Settings shortens the kinds a frame before the filter resets
                let route = Route.search(shown, filterSet.kinds.indices.contains(filter - 1) ? filterSet.kinds[filter - 1] : nil)
                SearchResultsLayer(route: route, hidden: app.isSearching)
                    .equatable()
            }
            if landing {
                SearchLanding(searches: app.history.searches, pick: search)
            } else if app.isSearching {
                SearchSuggestions(suggestions: suggestions, pick: search)
            }
        }
        // Our own bar, as on iPhone the system's field takes a row of its own and focus doesn't reach a toolbar field
        // The filters share it, as a bar on the results would dim the top of the choices over them
        .safeAreaBar(edge: .top) {
            VStack(spacing: 0) {
                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        SearchField(
                            prompt: "What do you want to play?", query: $query, isSearching: $app.isSearching,
                            focusRequests: focusRequests, keyboard: { app.searchKeyboardUp = $0 }
                        ) { search(query) }
                        // An iPad's rail has it
                        if !TabBar.isRail(sizeClass) { AccountButton(inline: true) }
                    }
                }
                .padding(.bottom, 4)
                if shown != nil, !app.isSearching {
                    PillGroup(titles: filterSet.titles, selection: $filter)
                        .padding(.vertical, 8)
                }
            }
            .padding(.horizontal, Metrics.pagePadding)
        }
        .onChange(of: app.isSearching) { _, active in
            // Each focus starts with the recent searches, even over the last query.
            typed = false
            guard !active else { return }
            if !suggestions.isEmpty { suggestions = [] }
            // Cancelled, the field names the results under it again.
            if let shown { query = shown }
        }
        .onChange(of: query) {
            if app.isSearching { typed = true }
        }
        // A page opened from a landing song's menu ends the search, or the keyboard would follow it there
        .onChange(of: app.navigation(for: .search).routes.isEmpty) { if !$1 { app.isSearching = false } }
        // Leaving the tab ends the search, as focus lost off screen may never report the keyboard gone
        .onChange(of: app.tab) {
            guard $1 != .search else { return }
            app.isSearching = false
            app.searchKeyboardUp = false
        }
        .onChange(of: app.hidesPodcasts) { filter = 0 }
        // The account's kinds come last, so only a pick among them falls off the end
        .onChange(of: app.isSignedIn) { if filter > self.filterSet.kinds.count { filter = 0 } }
        .onChange(of: app.requestedSearch, initial: true) { _, asked in
            guard let asked else { return }
            app.requestedSearch = nil
            if asked.isEmpty { focusRequests += 1 } else { search(asked) }
        }
        .task(id: suggestKey) { await suggest(suggestKey) }
    }

    /// Shows and episodes leave with podcasts hidden, and the account's own kinds signed out
    private var filterSet: FilterSet {
        Self.filterSets[(app.isSignedIn ? 2 : 0) + (app.hidesPodcasts ? 1 : 0)]
    }

    private var showsRecent: Bool {
        query.isEmpty || !typed
    }

    /// The query to suggest for, or nil when none is wanted, each change restarts the wait and drops the last request
    private var suggestKey: String? {
        guard app.isSearching, !showsRecent else { return nil }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        // A pasted link is opened on submit, never sent off for suggestions
        return trimmed.count >= Self.suggestFrom && !JamInvite.isPrivateText(trimmed) && LinkDestination(trimmed) == nil ? trimmed : nil
    }

    private func suggest(_ query: String?) async {
        guard let query else {
            if !suggestions.isEmpty { suggestions = [] }
            return
        }
        do {
            try await Task.sleep(for: Self.suggestDelay)
        } catch {
            return
        }
        let found = await app.api.suggestions(for: query)
        guard !Task.isCancelled else { return }
        suggestions = Array(found.prefix(Self.suggestionLimit))
    }

    private func search(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        app.isSearching = false
        if JamInvite.isPrivateText(trimmed) {
            query = ""
            if let link = LinkDestination(trimmed) { app.open(link) } else { app.sheet = .jam }
            return
        }
        // A pasted link opens or plays rather than going to YouTube as words
        if let link = LinkDestination(trimmed) { return app.open(link) }
        query = trimmed
        app.history.recordSearch(trimmed)
        app.navigation(for: .search).routes.removeAll()
        filter = 0
        shown = trimmed
    }
}

/// Equatable so typing in the search field never re-diffs the results page behind it
private struct SearchResultsLayer: View, Equatable {
    let route: Route
    let hidden: Bool

    @Environment(\.offPage) private var offPage

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.route == rhs.route && lhs.hidden == rhs.hidden
    }

    var body: some View {
        PageScreen(route: route)
            .id(route)
            .environment(\.offPage, offPage || hidden)
            .environment(\.fromSearch, true)
            // Covered by the choices while searching, so VoiceOver skips it
            .accessibilityHidden(hidden)
    }
}

/// Recent searches over the songs their results started, the page until something is typed
private struct SearchLanding: View {
    let searches: RecentSearches
    let pick: (String) -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !searches.queries.isEmpty {
                    SectionHeader(title: String(localized: "Recent searches"), more: nil)
                    ForEach(searches.queries, id: \.self) { query in
                        HStack(spacing: 0) {
                            SearchChoice(icon: .history, text: query, pick: pick)
                            IconButton(icon: .close, size: 44, iconSize: 16) {
                                // Animated, so the rows close up rather than snap
                                withAnimation { app.history.removeSearch(query) }
                            }
                            .accessibilityLabel("Remove \u{201C}\(query)\u{201D}")
                        }
                        .padding(.leading, Metrics.pagePadding + Metrics.rowPadding)
                        .padding(.trailing, Metrics.pagePadding - 6)
                    }
                }
                if !searches.played.isEmpty {
                    // A radio follows each, as after a song's card, and song rows need no measured width
                    let songs = TrackSection(title: String(localized: "Played from search"), tracks: searches.played, mode: .radio)
                    SectionRows(section: .tracks(songs), width: 0)
                }
            }
            .padding(.bottom, Metrics.pageBottom)
        }
        .tracksScroll()
        .background(theme.panel)
        .scrollDismissesKeyboard(.immediately)
        .overlay {
            // A drag still reaches the page under the prompt, so it can send the keyboard away
            if searches.queries.isEmpty, searches.played.isEmpty { SearchPrompt().allowsHitTesting(false) }
        }
    }
}

/// A recent search or a suggestion, the whole row searching for it
private struct SearchChoice: View {
    let icon: Icon
    let text: String
    let pick: (String) -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        Button { pick(text) } label: {
            HStack(spacing: 14) {
                IconView(icon: icon, size: 18, colour: theme.textSecondary)
                Text(text)
                    .scaledFont(15)
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct SearchSuggestions: View {
    let suggestions: [String]
    let pick: (String) -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        List {
            ForEach(suggestions, id: \.self) { suggestion in
                SearchChoice(icon: .search, text: suggestion, pick: pick)
                    .listRowBackground(theme.panel)
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .tracksScroll()
        .scrollContentBackground(.hidden)
        .background(theme.panel)
        .scrollDismissesKeyboard(.immediately)
    }
}

private struct SearchPrompt: View {
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 16) {
            IconView(icon: .search, size: 48, colour: theme.textDim)
            Text("What do you want to play?")
                .scaledFont(18, weight: .semibold)
                .foregroundStyle(theme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.panel)
    }
}
