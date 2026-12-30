import SwiftUI

/// The Search tab's field, and the one over Library's pages and playlists
struct SearchField: View {
    let prompt: LocalizedStringKey
    @Binding var query: String
    @Binding var isSearching: Bool
    var focusRequests = 0
    /// Told as the keyboard comes and goes, which `isSearching` outlasts
    var keyboard: (Bool) -> Void = { _ in }
    var submit: () -> Void = {}

    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var appeared = false

    var body: some View {
        HStack(spacing: 8) {
            IconView(icon: .search, size: 17, colour: theme.textSecondary)
            TextField(prompt, text: $query)
                .scaledFont(17)
                .foregroundStyle(theme.text)
                .focused($focused)
                .submitLabel(.search)
                .onSubmit(submit)
                .accessibilityAddTraits(.isSearchField)
                // Goes back when not searching, as the page's own gesture would
                .accessibilityAction(.escape) { if isSearching { isSearching = false } else { dismiss() } }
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
        .onChange(of: focused) {
            keyboard($1)
            if $1 { isSearching = true }
        }
        .onChange(of: isSearching) { focused = $1 }
        // Opened by a button it brings the keyboard, but not again on each return to its page
        .onAppear {
            if !appeared, isSearching { focused = true }
            appeared = true
        }
        .onChange(of: focusRequests) { focused = true }
    }
}
