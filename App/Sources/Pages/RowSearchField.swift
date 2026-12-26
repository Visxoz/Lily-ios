import SwiftUI
import YTMCore
import YTMPlayback

extension EnvironmentValues {
    /// What's typed in the page's search field
    @Entry var rowQuery = ""
}

/// On Library's pages and playlists alone. Goes outside a page's loading, so the field's there from the start
struct RowSearchField: ViewModifier {
    let route: Route
    /// Off until there are rows to search, with no change in looks
    var enabled = true

    @State private var query = ""
    @State private var isSearching = false

    func body(content: Content) -> some View {
        if route.searchesRows {
            content
                .environment(\.rowQuery, query)
                .scrollDismissesKeyboard(.immediately)
                // Our own field, as iOS drops the glass off `searchable` ones while going between two pages with them
                .safeAreaBar(edge: .top) {
                    SearchField(prompt: "Search", query: $query, isSearching: $isSearching)
                        .allowsHitTesting(enabled)
                        .accessibilityHidden(!enabled)
                        .padding(.horizontal, Metrics.pagePadding)
                        .padding(.bottom, 8)
                }
                .onChange(of: isSearching) { if !$1 { query = "" } }
        } else {
            content
        }
    }
}
