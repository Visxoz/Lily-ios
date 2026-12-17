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
        let needsRecents = app.isSearching || shown == nil
        let recents = needsRecents ? app.history.searches.queries : []
        // The results stay in the tree under the choices, so cancelling a search shows them again where they were.
        ZStack {
            if let shown {
                // Checked, as a switch flipped in Settings shortens the kinds a frame before the filter resets
                let route = Route.search(shown, filterSet.kinds.indices.contains(filter - 1) ? filterSet.kinds[filter - 1] : nil)
                SearchResultsLayer(route: route, hidden: app.isSearching)
                    .equatable()
            } else if recents.isEmpty {
                SearchPrompt()
            }
            // Before the first search, recent searches fill the page instead of waiting for focus.
            if app.isSearching || (shown == nil && !recents.isEmpty) {
                SearchChoices(
                    choices: showsRecent ? recents : suggestions,
                    recent: showsRecent,
                    pick: search
                )
            }
        }
        // Our own bar, as on iPhone the system's field takes a row of its own and focus doesn't reach a toolbar field
        // The filters share it, as a bar on the results would dim the top of the choices over them
        .safeAreaBar(edge: .top) {
            VStack(spacing: 0) {
                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        SearchField(query: $query, isSearching: $app.isSearching, focusRequests: focusRequests) { search(query) }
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
        return trimmed.count >= Self.suggestFrom && LinkDestination(trimmed) == nil ? trimmed : nil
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
            // Covered by the choices while searching, so VoiceOver skips it
            .accessibilityHidden(hidden)
    }
}

private struct SearchField: View {
    @Binding var query: String
    @Binding var isSearching: Bool
    let focusRequests: Int
    let submit: () -> Void

    @Environment(\.theme) private var theme
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            IconView(icon: .search, size: 17, colour: theme.textSecondary)
            TextField("What do you want to play?", text: $query)
                .scaledFont(17)
                .foregroundStyle(theme.text)
                .focused($focused)
                .submitLabel(.search)
                .onSubmit(submit)
                .accessibilityAddTraits(.isSearchField)
                .accessibilityAction(.escape) { isSearching = false }
            if isSearching {
                // Clears the text first, as the system's field does, then ends the search.
                IconButton(icon: .close, size: 44, iconSize: 15) {
                    if query.isEmpty { isSearching = false } else { query = "" }
                }
                .accessibilityLabel(query.isEmpty ? "Cancel" : "Clear text")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, isSearching ? 0 : 14)
        .frame(maxWidth: .infinity, minHeight: 44)
        // The whole capsule focuses the field, not only its line of text.
        .contentShape(Capsule())
        .onTapGesture { focused = true }
        .glassEffect(.regular.interactive(), in: Capsule())
        // Only focus starts a search: the keyboard going, as a scroll or a sheet sends it, leaves the search open.
        .onChange(of: focused) { if $1 { isSearching = true } }
        .onChange(of: isSearching) { focused = $1 }
        .onChange(of: focusRequests) { focused = true }
    }
}

private struct SearchChoices: View {
    let choices: [String]
    let recent: Bool
    let pick: (String) -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        List {
            ForEach(choices, id: \.self) { choice in
                HStack(spacing: 14) {
                    Button { pick(choice) } label: {
                        HStack(spacing: 14) {
                            IconView(icon: recent ? .history : .search, size: 18, colour: theme.textSecondary)
                            Text(choice)
                                .scaledFont(15)
                                .foregroundStyle(theme.text)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if recent {
                        IconButton(icon: .close, iconSize: 16) { remove(choice) }
                            .accessibilityLabel("Remove \u{201C}\(choice)\u{201D}")
                    }
                }
                .listRowBackground(theme.panel)
                .listRowSeparator(.hidden)
                .swipeActions(edge: .trailing) {
                    if recent {
                        Button("Remove", role: .destructive) { remove(choice) }
                    }
                }
            }
        }
        .listStyle(.plain)
        .tracksScroll()
        .scrollContentBackground(.hidden)
        .background(theme.panel)
        .scrollDismissesKeyboard(.immediately)
    }

    /// Animated, so rows slide out rather than snap.
    private func remove(_ choice: String) {
        withAnimation { app.history.removeSearch(choice) }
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
