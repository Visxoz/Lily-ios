import SwiftUI

/// Library's title, search and account button in one row, the search field opening over the title
struct LibraryBar: View {
    /// Off until there are rows to search
    let canSearch: Bool
    @Binding var query: String
    @Binding var isSearching: Bool

    @Environment(\.theme) private var theme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                if isSearching {
                    SearchField(prompt: "Search", query: $query, isSearching: $isSearching)
                } else {
                    Text("Library")
                        .pageTitle(32)
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                    if canSearch {
                        IconButton(icon: .search, size: AccountButton.inlineEdge, iconSize: 22, colour: theme.text) {
                            isSearching = true
                        }
                        .glassEffect(.regular.interactive(), in: Circle())
                        .accessibilityLabel("Search")
                    }
                }
                // An iPad's rail has it
                if !TabBar.isRail(sizeClass) { AccountButton(inline: true) }
            }
            .frame(minHeight: AccountButton.inlineEdge)
        }
        .padding(.horizontal, Metrics.pagePadding)
        .padding(.bottom, 4)
        .animation(reduceMotion ? nil : Theme.fast, value: isSearching)
    }
}
